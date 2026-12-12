#!/usr/bin/env python3
"""Deterministic pre-review and pre-export gate for define-done-and-grading contracts.

Checks mechanical invariants before LLM review (`--stage pre-review`) and before
handoff/export (`--stage export`, default):
  1. SEC      - Required sections (Definition Of Done, How You're Graded, Contract Review),
                non-empty Revision & Budget, and exact-token Exit enum (`pending` allowed
                only at `--stage pre-review`, rejected at `--stage export`).
  2. SCHEMA   - Wrapped or single-line card headers, explicit detection of malformed card
                headers (missing/invalid tier), unique IDs, and all 6 required fields
                explicitly present on every card (no combined/shorthand fields).
  3. AUTH     - Authority uses only {agent, gate, grader} with optional simple stage tags
                like `grader (build); gate (formal)` (rejects prose/actor alternatives).
  4. DAG      - Parses plain or Markdown-formatted (`U1`, **U1**) prerequisite IDs, rejects
                empty/dangling prerequisite clauses, cycles, and self-including review cards.
  5. INFERRED - Keyed `[inferred: <ID>]` markers pair 1-to-1 with `- **<ID>** [inferred]`
                rows in `## Assumptions` carrying non-empty `Source:` and `Invalidated if:`.
  6. BLOCKERS - Structured `- **<IDs|Adoption>**: <dep> | Resolver: <who> | Clears when: <cond>`.
  7. REF      - Role-based referent check: existing inputs/scripts in `Context`, `Basis`, and
                `Verify` (all path args, excluding declared deliverables from `Request` /
                `Expected` / `Evidence` and `--output` targets) must exist on disk or be
                declared in `## Blockers`.
  8. DELTA    - Optional `--diff-from <prev.md>` deterministically computes changed-card ratio
                |C| / |U| and grading-rule changes for the <=30% Round-2 delta threshold.
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import shlex
import stat
import sys
from dataclasses import asdict, dataclass, field
from pathlib import Path

REQUIRED_FIELDS = ("Basis", "Expected", "Verify", "Edge/negative", "Evidence", "Authority")
VALID_AUTHORITIES = {"agent", "gate", "grader"}
EXPORT_EXITS = ("pass", "needs-revision", "stalled", "conflicting", "budget-exhausted", "NOT RUN")
PREREVIEW_EXITS = EXPORT_EXITS + ("pending",)

H1_RE = re.compile(r"^ {0,3}#\s+(.+?)\s*$")
H2_RE = re.compile(r"^ {0,3}##\s+(.+?)\s*$")
H3_RE = re.compile(r"^ {0,3}###\s+(.+?)\s*$")
CARD_RE = re.compile(
    r"^ {0,3}-\s+\*\*(?P<id>[A-Za-z][A-Za-z0-9_-]*)\*\*\s+(?P<outcome>.+?)\s+"
    r"\*\((?P<tier>mandatory|supporting)(?:[;,]\s*(?P<meta>[^)]+))?\)\*\s*$"
)
CARD_CANDIDATE_RE = re.compile(r"^ {0,3}-\s+\*\*(?P<id>[A-Za-z][A-Za-z0-9_-]*)\*\*(?:\s+|$)")
FIELD_RE = re.compile(r"^\s{2,7}-\s+(?P<name>[A-Za-z][A-Za-z /_-]*?):\s*(?P<val>.*)$")
BULLET_RE = re.compile(r"^-\s+(.+)$")
INLINE_CODE_RE = re.compile(r"`([^`\n]+)`")
# A second evaluator named in a check: "plus grader review", "assessment by the reviewer", "checked by a human"
HYBRID_GRADER_RE = re.compile(
    r"\b(?:grader|reviewer|evaluator|assessor)s?\b|\bby\s+(?:an?\s+|the\s+)?humans?\b(?![- ]readable)",
    re.IGNORECASE,
)

# Keyed inference tags: `[inferred: A1]` or `[inferred:A1]`; bare `[inferred...]` caught separately
KEYED_INFERRED_RE = re.compile(r"\[inferred\s*:\s*([A-Za-z][A-Za-z0-9_-]*)\]", re.IGNORECASE)
ANY_INFERRED_RE = re.compile(r"\[inferred(?:\s*[:;][^\]]*)?\]", re.IGNORECASE)
ASSUMPTION_ROW_RE = re.compile(
    r"^-\s+(?:\*\*(?P<id1>[A-Za-z][A-Za-z0-9_-]*)\*\*\s+\[inferred(?:\s*:\s*(?P<id2>[A-Za-z][A-Za-z0-9_-]*))?\]|"
    r"\[inferred\s*:\s*(?P<id3>[A-Za-z][A-Za-z0-9_-]*)\])\s*(?P<rest>.+)$",
    re.IGNORECASE,
)

# Structured blocker row: `- **U1, U2**: <dep> | Resolver: <who> | Clears when: <cond>`
BLOCKER_ROW_RE = re.compile(
    r"^-\s+\*\*(?P<targets>[^*]+)\*\*\s*:\s*(?P<dep>[^|]+?)\s*\|\s*"
    r"Resolver:\s*(?P<resolver>[^|]+?)\s*\|\s*Clears when:\s*(?P<clears>.+?)\s*$",
    re.IGNORECASE,
)

STRICT_PREREQ_PREFIX_RE = re.compile(
    r"^\s*Prerequisites?:\s*(?P<list>[^.;\n]+?)\s*(?:[.;]|$)",
    re.IGNORECASE,
)
ANY_PREREQ_WORD_RE = re.compile(r"\bprerequisites?\b", re.IGNORECASE)
STRICT_ID_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_-]*$")
ID_RANGE_RE = re.compile(r"\b([A-Za-z]+)(\d+)\s*[–-]\s*\1(\d+)\b")
ROW_CACHE_RE = re.compile(r"\b(?:[A-Z]{1,4}-?\d+)(?:\s*,\s*[A-Z]{1,4}-?\d+){4,}")
ROW_CACHE_HARD_RE = re.compile(r"\b(?:[A-Z]{1,4}-?\d+)(?:\s*,\s*[A-Z]{1,4}-?\d+){9,}")
STAGE_PAREN_RE = re.compile(r"^\(\s*(?:stage\s+)?[A-Za-z0-9_-]+\s*\)$")

EXIT_LINE_RE = re.compile(
    r"^-\s+\*{0,2}Exit(?:\s+and\s+basis)?\*{0,2}:\s*(?P<val>.*?)\s*$",
    re.IGNORECASE,
)
REV_LINE_RE = re.compile(r"^-\s+\*{0,2}Revision\*{0,2}:\s*(?P<val>.*?)\s*$", re.IGNORECASE)
BUDGET_LINE_RE = re.compile(r"^-\s+\*{0,2}Budget\*{0,2}:\s*(?P<val>.*?)\s*$", re.IGNORECASE)
ROUND_LINE_RE = re.compile(r"^-\s+\*{0,2}Round\*{0,2}:\s*(?P<n>\d+)\s*/\s*(?P<max>\d+)", re.IGNORECASE)
CAP_OVERRIDE_RE = re.compile(r"^-\s+\*{0,2}Owner-Cap-Override\*{0,2}:\s*(?P<val>.+?)\s*$", re.IGNORECASE)
AMENDMENT_LINE_RE = re.compile(r"^-\s+\*{0,2}Amendment\*{0,2}:\s*(?P<val>.+?)\s*$", re.IGNORECASE)
SPRAWL_WAIVER_RE = re.compile(r"^-\s+\*{0,2}Owner-Sprawl-Waiver\*{0,2}:\s*(?P<val>.+?)\s*$", re.IGNORECASE)
PSEUDO_BLOCKER_RE = re.compile(r"\b(?:resolve|must\s+resolve|settle)\s+before\s+(?:design|build|implementation)\s+lock\b", re.IGNORECASE)

SHELL_VERBS = {
    "shasum", "git", "python", "python3", "uv", "pytest", "npm", "npx", "pnpm",
    "bun", "node", "bash", "sh", "zsh", "curl", "jq", "rg", "grep", "ls", "find",
    "treehouse", "omp", "claude", "tc", "agy", "dsh", "echo", "cat", "diff",
    "chmod", "mv", "cp", "rm", "mkdir", "touch", "ps", "sudo", "launchctl", "env",
}
OUTPUT_FLAGS = {"-o", "--output", "--out", "--outfile", "--write", "--save"}
PATH_EXTS = (
    ".py", ".sh", ".md", ".json", ".jsonl", ".toml", ".yaml", ".yml",
    ".ts", ".tsx", ".js", ".go", ".rs", ".c", ".h", ".conf", ".tsv",
    ".csv", ".txt", ".sha256", ".out", ".log", ".html", ".sql",
)
OS_ROOT_PREFIXES = (
    "/Users/", "/Volumes/", "/tmp/", "/var/", "/etc/", "/opt/",
    "/System/", "/Library/", "/bin/", "/usr/", "/home/", "/private/",
)
SKIP_WALK_DIRS = {".git", "node_modules", ".venv", "venv", "__pycache__", ".treehouse", ".pool", "projects", "data", ".lavish"}
DELIVERABLE_CUE_RE = re.compile(
    r"\b(?:implement|create|write|writes|generate|produce|produces|add|build|author|emit|export\s+to)\b",
    re.IGNORECASE,
)


@dataclass
class Issue:
    code: str
    severity: str  # "error" | "warning"
    line: int
    card: str | None
    message: str


@dataclass
class Card:
    cid: str
    tier: str
    outcome: str
    line: int
    group: str
    meta: str = ""
    raw_source: str = ""
    fields: dict[str, str] = field(default_factory=dict)
    field_lines: dict[str, int] = field(default_factory=dict)
    shorthand_fields: list[tuple[str, int]] = field(default_factory=list)

    def canonical_signature(self) -> str:
        return f"{self.group}\x1f{self.raw_source}"


@dataclass
class WorkspaceIndex:
    roots: list[Path]
    basenames: set[str]

    @classmethod
    def build(cls, roots: list[Path], max_depth: int = 5) -> WorkspaceIndex:
        basenames: set[str] = set()
        dedup_roots: list[Path] = []
        for r in roots:
            if r is not None and r.exists() and r not in dedup_roots:
                dedup_roots.append(r)
        for root in dedup_roots:
            root_parts = len(root.parts)
            for dirpath, dirnames, filenames in os.walk(root):
                dp = Path(dirpath)
                depth = len(dp.parts) - root_parts
                dirnames[:] = [d for d in dirnames if d not in SKIP_WALK_DIRS and depth < max_depth]
                for fn in filenames:
                    basenames.add(fn)
        return cls(roots=dedup_roots, basenames=basenames)


def strip_fences(lines: list[str]) -> list[tuple[int, str]]:
    visible: list[tuple[int, str]] = []
    in_fence = False
    fence_char = ""
    fence_len = 0
    for idx, raw in enumerate(lines, start=1):
        stripped = raw.lstrip(" ")
        indent = len(raw) - len(stripped)
        if indent <= 3 and (stripped.startswith("```") or stripped.startswith("~~~")):
            ch = stripped[0]
            run = len(stripped) - len(stripped.lstrip(ch))
            rest = stripped[run:].strip()
            if not in_fence:
                in_fence = True
                fence_char = ch
                fence_len = run
                continue
            if ch == fence_char and run >= fence_len and rest == "":
                in_fence = False
                continue
        if not in_fence:
            visible.append((idx, raw))
    return visible


def coalesce_wrapped_card_headers(sec_lines: list[tuple[int, str]]) -> list[tuple[int, str]]:
    """Join wrapped top-level `- **ID** ...` card headers where `*(mandatory)*` wraps to next line."""
    out: list[tuple[int, str]] = []
    i = 0
    while i < len(sec_lines):
        lineno, line = sec_lines[i]
        if CARD_CANDIDATE_RE.match(line) and not CARD_RE.match(line):
            merged = line.rstrip()
            j = i + 1
            while j < len(sec_lines):
                _, nxt = sec_lines[j]
                # Continuation line is indented 2-4 spaces and NOT a `- Field:` bullet
                if re.match(r"^\s{2,4}(?!-\s)\S", nxt):
                    merged += " " + nxt.strip()
                    j += 1
                    if CARD_RE.match(merged):
                        break
                else:
                    break
            out.append((lineno, merged))
            i = j
        else:
            out.append((lineno, line))
            i += 1
    return out


def expand_id_ranges(text: str) -> list[str]:
    cleaned = text.replace("`", "").replace("*", "")
    out: list[str] = []
    for match in ID_RANGE_RE.finditer(cleaned):
        prefix, start_s, end_s = match.group(1), int(match.group(2)), int(match.group(3))
        if start_s <= end_s and (end_s - start_s) <= 50:
            out.extend(f"{prefix}{n}" for n in range(start_s, end_s + 1))
    return out


def parse_strict_id_items(raw_list: str) -> tuple[list[str], list[str]]:
    """Parse comma-separated criterion IDs or ID ranges, returning `(valid_ids, bad_tokens)`."""
    raw_items = [item.strip() for item in raw_list.split(",")]
    if not raw_items or any(not it for it in raw_items):
        return [], [raw_list]
    valid: list[str] = []
    bad: list[str] = []
    for item in raw_items:
        clean_item = item.strip("`* ")
        range_ids = expand_id_ranges(clean_item)
        if range_ids and ID_RANGE_RE.fullmatch(clean_item):
            for rid in range_ids:
                if rid not in valid:
                    valid.append(rid)
        elif STRICT_ID_RE.fullmatch(clean_item):
            if clean_item not in valid:
                valid.append(clean_item)
        else:
            bad.append(item)
    return valid, bad


def parse_authority_strict(raw: str) -> tuple[set[str], list[str]]:
    """Allow only {agent, gate, grader} separated by | ; , with optional simple `(stage)` tags."""
    parts = [p.strip() for p in re.split(r"[|;,]", raw) if p.strip()]
    valid: set[str] = set()
    invalid: list[str] = []
    for part in parts:
        clean_part = part.strip("`* ").strip()
        # Allow optional trailing simple stage qualifier like `grader (build)`
        m_stage = re.match(r"^([A-Za-z]+)\s*(\([^)]*\))$", clean_part)
        if m_stage:
            base_tok, paren = m_stage.group(1).lower(), m_stage.group(2)
            if base_tok in VALID_AUTHORITIES and STAGE_PAREN_RE.match(paren):
                valid.add(base_tok)
            else:
                invalid.append(part)
        elif clean_part.lower() in VALID_AUTHORITIES:
            valid.add(clean_part.lower())
        else:
            invalid.append(part)
    return valid, invalid


def match_exact_exit(raw_val: str, allowed_exits: tuple[str, ...]) -> str | None:
    """Match an exact exit token followed only by end-of-string or an explicit separator."""
    s = raw_val.strip().strip("*`").strip()
    for ex in sorted(allowed_exits, key=len, reverse=True):
        pat = rf"^{re.escape(ex)}(?:\s*(?:—|--|-|:|;|\().*)?$"
        if re.match(pat, s):
            return ex
    return None


def _clean_single_path_candidate(tok: str) -> str | None:
    s = tok.strip().strip("\"'(),;:")
    if not s or "<" in s or ">" in s:
        return None
    if s.startswith("/") and not s.startswith(OS_ROOT_PREFIXES):
        return None
    if s.startswith(("-", "http://", "https://", "$", "~")):
        return None
    if "=" in s or (":" in s and not s.startswith("/")):
        return None
    first_word = s.split("/")[0]
    if first_word in SHELL_VERBS and "/" not in s:
        return None
    if s.startswith((
        "refs/", "origin/", "repair/", "fm/", "archive/", "ship/",
        "openai-codex/", "zai/", "openrouter/", "google/", "anthropic/",
    )):
        return None
    if s in (".git", ".env", "__pycache__/", ".DS_Store", ".git/hooks", ".git/objects", ".git/config"):
        return None
    if "/" in s or s.endswith(PATH_EXTS):
        return s
    return None


def extract_code_span_paths(span: str, include_outputs: bool = True) -> list[str]:
    """Extract all concrete path tokens from an inline code span (command or single path).

    When `include_outputs=False` (used on `Verify:`), skips arguments immediately following
    output flags (`--output`, `-o`, `>`) so planned command outputs are not treated as
    pre-existing input prerequisites.
    """
    s = span.strip()
    if not s:
        return []
    if " " not in s:
        single = _clean_single_path_candidate(s)
        return [single] if single else []

    try:
        tokens = shlex.split(s)
    except ValueError:
        tokens = s.split()

    paths: list[str] = []
    skip_next = False
    for idx, tok in enumerate(tokens):
        if skip_next:
            skip_next = False
            continue
        if not include_outputs:
            if tok in OUTPUT_FLAGS or tok in (">", ">>"):
                skip_next = True
                continue
            if any(tok.startswith(flag + "=") for flag in OUTPUT_FLAGS):
                continue
        if idx == 0 and tok in SHELL_VERBS:
            continue
        # Handle `--fixture=fixtures/missing.json`
        if tok.startswith("--") and "=" in tok:
            _, val = tok.split("=", 1)
            cand = _clean_single_path_candidate(val)
            if cand and cand not in paths:
                paths.append(cand)
            continue
        cand = _clean_single_path_candidate(tok)
        if cand and cand not in paths:
            paths.append(cand)
    return paths


def resolve_candidate_path(raw_path: str, index: WorkspaceIndex) -> bool:
    cleaned = raw_path.rstrip(".,;:")
    if cleaned.startswith("W/"):
        cleaned = cleaned[2:]

    if Path(cleaned).is_absolute():
        p = Path(cleaned)
        if "*" in cleaned or "?" in cleaned:
            return bool(glob.glob(cleaned)) or p.parent.exists()
        return p.exists()

    for root in index.roots:
        target = root / cleaned
        if "*" in cleaned or "?" in cleaned:
            if glob.glob(str(target)):
                return True
            if target.parent.exists() and "/" in cleaned:
                return True
        elif target.exists():
            return True

    if "/" not in cleaned and "*" not in cleaned and "?" not in cleaned:
        return cleaned in index.basenames

    return False


def parse_sections_and_cards(
    raw_text: str,
) -> tuple[dict[str, list[tuple[int, str]]], dict[str, int], list[Card], str, list[Issue]]:
    all_lines = raw_text.splitlines()
    visible = strip_fences(all_lines)
    visible_line_nums = {ln for ln, _ in visible}
    issues: list[Issue] = []
    sections: dict[str, list[tuple[int, str]]] = {"__preamble__": []}
    section_start: dict[str, int] = {}
    current_h2 = "__preamble__"

    for lineno, line in visible:
        m2 = H2_RE.match(line)
        if m2:
            norm_h2 = re.sub(r"\s*\([^)]*\)\s*$", "", m2.group(1).strip()).strip()
            if norm_h2 in section_start and norm_h2 in {
                "Definition Of Done",
                "How You're Graded",
                "Assumptions",
                "Blockers",
                "Contract Review",
            }:
                issues.append(
                    Issue(
                        "SEC_DUP_SECTION",
                        "error",
                        lineno,
                        None,
                        f"Duplicate '## {norm_h2}' section at line {lineno} (first at line {section_start[norm_h2]}).",
                    )
                )
            current_h2 = norm_h2
            sections.setdefault(current_h2, [])
            section_start.setdefault(current_h2, lineno)
            continue
        if H1_RE.match(line):
            current_h2 = "__h1__"
            sections.setdefault(current_h2, [])
            continue
        sections[current_h2].append((lineno, line))

    cards: list[Card] = []
    seen_ids: dict[str, int] = {}
    current_group = ""
    current_card: Card | None = None
    last_field: str | None = None

    dod_lines = coalesce_wrapped_card_headers(sections.get("Definition Of Done", []))
    dod_start_line = section_start.get("Definition Of Done")
    dod_end_line = len(all_lines)
    found_dod = False
    for vis_ln, vis_txt in visible:
        m2 = H2_RE.match(vis_txt)
        if m2:
            norm = re.sub(r"\s*\([^)]*\)\s*$", "", m2.group(1).strip()).strip()
            if norm == "Definition Of Done":
                found_dod = True
            elif found_dod:
                dod_end_line = vis_ln - 1
                break

    card_boundaries: list[tuple[Card, int]] = []
    next_stop_lines: list[int] = []

    for lineno, line in dod_lines:
        m3 = H3_RE.match(line)
        if m3:
            next_stop_lines.append(lineno)
            current_group = m3.group(1).strip()
            current_card = None
            last_field = None
            continue
        mc = CARD_RE.match(line)
        if mc:
            next_stop_lines.append(lineno)
            cid = mc.group("id")
            if cid in seen_ids:
                issues.append(
                    Issue("SCHEMA_DUP_ID", "error", lineno, cid, f"Duplicate criterion ID '{cid}' (first at line {seen_ids[cid]}).")
                )
            else:
                seen_ids[cid] = lineno
            current_card = Card(
                cid=cid,
                tier=mc.group("tier"),
                outcome=mc.group("outcome").strip(),
                line=lineno,
                group=current_group,
                meta=(mc.group("meta") or "").strip(),
            )
            cards.append(current_card)
            card_boundaries.append((current_card, lineno))
            last_field = None
            continue
        # Detect malformed card header (`- **ID** ...` missing valid `*(mandatory | supporting)*`)
        m_bad = CARD_CANDIDATE_RE.match(line)
        if m_bad:
            next_stop_lines.append(lineno)
            bad_id = m_bad.group("id")
            issues.append(
                Issue(
                    "SCHEMA_BAD_CARD_HEADER",
                    "error",
                    lineno,
                    bad_id,
                    f"Malformed card header for '{bad_id}': must end with '*(mandatory)*' or '*(supporting)*'.",
                )
            )
            current_card = None
            last_field = None
            continue

        if current_card is not None:
            mf = FIELD_RE.match(line)
            if mf:
                fname = mf.group("name").strip()
                fval = mf.group("val").strip()
                if "/" in fname and fname != "Edge/negative":
                    current_card.shorthand_fields.append((fname, lineno))
                    last_field = None
                elif fname in REQUIRED_FIELDS:
                    current_card.fields[fname] = fval
                    current_card.field_lines[fname] = lineno
                    last_field = fname
                else:
                    issues.append(
                        Issue(
                            "SCHEMA_UNKNOWN_FIELD",
                            "error",
                            lineno,
                            current_card.cid,
                            f"Non-schema subfield '{fname}:' on {current_card.cid} (allowed: {', '.join(REQUIRED_FIELDS)}).",
                        )
                    )
                    last_field = None
            elif last_field is not None:
                if line.strip() == "":
                    current_card.fields[last_field] += "\n"
                elif line.startswith("    ") or line.startswith("\t") or re.match(r"^\s{2,3}(?!-\s)\S", line):
                    current_card.fields[last_field] += "\n" + line
                elif not current_card.fields[last_field].endswith("\n") and not re.match(r"^ {0,3}(?:[-*+]|\d+[.)]|#)\s", line):
                    current_card.fields[last_field] += "\n" + line
                else:
                    current_card = None
                    last_field = None

    # Populate exact raw_source slice per card (stopping before unindented non-card lines)
    sorted_stops = sorted(set(next_stop_lines + [dod_end_line + 1]))
    card_line_set: set[int] = set()
    for c_obj, start_ln in card_boundaries:
        max_end_ln = dod_end_line
        for st in sorted_stops:
            if st > start_ln:
                max_end_ln = st - 1
                break
        last_card_ln = start_ln
        in_indented_fence = False
        fence_ch = ""
        fence_run = 0
        for ln in range(start_ln + 1, max_end_ln + 1):
            raw_ln = all_lines[ln - 1]
            if in_indented_fence:
                s_ln = raw_ln.lstrip(" \t")
                if s_ln.startswith(fence_ch):
                    run = len(s_ln) - len(s_ln.lstrip(fence_ch))
                    if run >= fence_run and s_ln[run:].strip() == "":
                        in_indented_fence = False
                last_card_ln = ln
                continue
            if raw_ln.strip() == "":
                if len(raw_ln) >= 4:
                    last_card_ln = ln
                continue
            indent = len(raw_ln) - len(raw_ln.lstrip(" "))
            if indent >= 2 or raw_ln.startswith("\t"):
                s_ln = raw_ln.lstrip(" \t")
                if s_ln.startswith("```") or s_ln.startswith("~~~"):
                    fence_ch = s_ln[0]
                    fence_run = len(s_ln) - len(s_ln.lstrip(fence_ch))
                    in_indented_fence = True
                last_card_ln = ln
            else:
                break
        c_obj.raw_source = "\n".join(all_lines[start_ln - 1 : last_card_ln])
        card_line_set.update(range(start_ln, last_card_ln + 1))

    card_start_to_cid = {c.line: c.cid for c in cards}
    dod_chunks: list[str] = []
    if dod_start_line is not None:
        cur_chunk: list[str] = []
        after_cid = ""
        chunk_after_cid = ""
        for ln in range(dod_start_line, dod_end_line + 1):
            if ln in card_line_set:
                joined = "\n".join(cur_chunk).strip("\n")
                if joined.strip():
                    dod_chunks.append(f"{chunk_after_cid}\x1f{joined}")
                cur_chunk = []
                if ln in card_start_to_cid:
                    after_cid = card_start_to_cid[ln]
                chunk_after_cid = after_cid
                continue
            raw_ln = all_lines[ln - 1]
            if ln in visible_line_nums and H3_RE.match(raw_ln):
                joined = "\n".join(cur_chunk).strip("\n")
                if joined.strip():
                    dod_chunks.append(f"{chunk_after_cid}\x1f{joined}")
                cur_chunk = [raw_ln]
                after_cid = ""
                chunk_after_cid = ""
                continue
            cur_chunk.append(raw_ln)
        joined = "\n".join(cur_chunk).strip("\n")
        if joined.strip():
            dod_chunks.append(f"{chunk_after_cid}\x1f{joined}")
    dod_framing = "\x1e".join(dod_chunks)

    return sections, section_start, cards, dod_framing, issues


def raw_unfenced_sections(raw_text: str) -> dict[str, str]:
    """Slice raw text by non-fenced H2 headings, retaining the raw H2 heading line and fenced blocks."""
    all_lines = raw_text.splitlines()
    visible_line_nums = {ln for ln, _ in strip_fences(all_lines)}
    buckets: dict[str, list[str]] = {"__preamble__": []}
    current_h2 = "__preamble__"
    for idx, line in enumerate(all_lines, start=1):
        if idx in visible_line_nums:
            m2 = H2_RE.match(line)
            if m2:
                current_h2 = re.sub(r"\s*\([^)]*\)\s*$", "", m2.group(1).strip()).strip()
                buckets.setdefault(current_h2, [])
                buckets[current_h2].append(line)
                continue
        buckets[current_h2].append(line)
    return {k: "\n".join(v).strip("\n") for k, v in buckets.items()}


def compute_delta_summary(prev_text: str, curr_text: str, curr_cards: list[Card], curr_dod_framing: str) -> dict:
    _, _, prev_cards, prev_dod_framing, _ = parse_sections_and_cards(prev_text)
    prev_raw_secs = raw_unfenced_sections(prev_text)
    curr_raw_secs = raw_unfenced_sections(curr_text)
    prev_map = {c.cid: c.canonical_signature() for c in prev_cards}
    curr_map = {c.cid: c.canonical_signature() for c in curr_cards}
    union_ids = sorted(set(prev_map) | set(curr_map))
    changed_ids = sorted(cid for cid in union_ids if prev_map.get(cid) != curr_map.get(cid))
    grading_changed = prev_raw_secs.get("How You're Graded", "") != curr_raw_secs.get("How You're Graded", "")
    non_review_secs = (set(prev_raw_secs) | set(curr_raw_secs)) - {"Definition Of Done", "How You're Graded", "Contract Review"}
    inputs_changed = (prev_dod_framing != curr_dod_framing) or any(
        prev_raw_secs.get(sec, "") != curr_raw_secs.get(sec, "") for sec in non_review_secs
    )
    ratio = (len(changed_ids) / len(union_ids)) if union_ids else 1.0
    mode = "delta" if (ratio <= 0.30 and not grading_changed and not inputs_changed and len(changed_ids) > 0) else "full"
    return {
        "union_count": len(union_ids),
        "changed_count": len(changed_ids),
        "changed_ids": changed_ids,
        "delta_ratio": round(ratio, 4),
        "grading_changed": grading_changed,
        "inputs_changed": inputs_changed,
        "recommended_round2_mode": mode,
    }


def _validate_safe_regular_file(p: Path) -> str | None:
    try:
        st = os.lstat(p)
    except OSError as exc:
        return f"Cannot stat '{p}': {exc}"
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        return f"Target '{p}' must be a regular non-symlink file."
    return None


def _extract_contract_exit(raw_text: str) -> str | None:
    secs, _, _, _, _ = parse_sections_and_cards(raw_text)
    for _, line in secs.get("Contract Review", []):
        me = EXIT_LINE_RE.match(line)
        if me:
            return match_exact_exit(me.group("val").strip(), PREREVIEW_EXITS)
    return None


def check_contract(
    contract_path: Path,
    repo_root: Path,
    work_root: Path | None = None,
    max_words: int = 2500,
    stage: str = "export",
    diff_from: Path | None = None,
    hard_max_words: int = 4000,
    logical_path: Path | None = None,
) -> dict:
    unsafe_err = _validate_safe_regular_file(contract_path)
    if unsafe_err is not None:
        return {
            "file": str(contract_path),
            "stage": stage,
            "ok": False,
            "words": 0,
            "lines": 0,
            "cards": 0,
            "mandatory_cards": 0,
            "checked_paths": 0,
            "error_count": 1,
            "warning_count": 0,
            "issues": [asdict(Issue("BOUNDARY_UNSAFE_FILE", "error", 1, None, unsafe_err))],
        }
    if diff_from is not None:
        unsafe_diff_err = _validate_safe_regular_file(diff_from)
        if unsafe_diff_err is not None:
            return {
                "file": str(contract_path),
                "stage": stage,
                "ok": False,
                "words": 0,
                "lines": 0,
                "cards": 0,
                "mandatory_cards": 0,
                "checked_paths": 0,
                "error_count": 1,
                "warning_count": 0,
                "issues": [asdict(Issue("BOUNDARY_UNSAFE_FILE", "error", 1, None, unsafe_diff_err))],
            }

    raw_text = contract_path.read_text(encoding="utf-8")
    all_lines = raw_text.splitlines()
    sections, section_start, cards, dod_framing, issues = parse_sections_and_cards(raw_text)

    if work_root is None:
        for _, line in sections.get("__preamble__", []):
            m_w = re.search(r"relative to\s+`([^`]+)`", line)
            if m_w and Path(m_w.group(1)).exists():
                work_root = Path(m_w.group(1))
                break

    search_roots: list[Path] = [repo_root]
    if work_root is not None:
        search_roots.insert(0, work_root)
        if (work_root / "pkg").is_dir():
            search_roots.insert(1, work_root / "pkg")
    ws_index = WorkspaceIndex.build(search_roots)

    # 1. SEC: Required sections & Contract Review fields
    for req_sec in ("Definition Of Done", "How You're Graded", "Contract Review"):
        if req_sec not in sections:
            issues.append(Issue("SEC_MISSING", "error", 1, None, f"Missing required section '## {req_sec}'."))

    allowed_exits = PREREVIEW_EXITS if stage == "pre-review" else EXPORT_EXITS
    if "Contract Review" in sections:
        cr_lines = sections["Contract Review"]
        rev_val: str | None = None
        exit_val: str | None = None
        exit_line = section_start["Contract Review"]
        rev_line = section_start["Contract Review"]
        budget_val: str | None = None
        budget_line = section_start["Contract Review"]
        round_pair: tuple[int, int] | None = None
        round_line = section_start["Contract Review"]
        cap_override: str | None = None
        amendment_ref: str | None = None
        sprawl_waiver: str | None = None

        for lineno, line in cr_lines:
            mr = REV_LINE_RE.match(line)
            if mr:
                rev_val = mr.group("val").strip()
                rev_line = lineno
            me = EXIT_LINE_RE.match(line)
            if me:
                exit_val = me.group("val").strip()
                exit_line = lineno
            mb = BUDGET_LINE_RE.match(line)
            if mb:
                budget_val = mb.group("val").strip()
                budget_line = lineno
            mrd = ROUND_LINE_RE.match(line)
            if mrd:
                round_pair = (int(mrd.group("n")), int(mrd.group("max")))
                round_line = lineno
            mco = CAP_OVERRIDE_RE.match(line)
            if mco:
                cap_override = mco.group("val").strip()
            mam = AMENDMENT_LINE_RE.match(line)
            if mam:
                amendment_ref = mam.group("val").strip()
            msw = SPRAWL_WAIVER_RE.match(line)
            if msw:
                sprawl_waiver = msw.group("val").strip()

        if rev_val is None:
            issues.append(Issue("SEC_REVIEW_REV", "error", rev_line, None, "Contract Review omits '- Revision: <id>'."))
        elif not rev_val:
            issues.append(Issue("SEC_REVIEW_REV_EMPTY", "error", rev_line, None, "Contract Review '- Revision:' cannot be empty."))

        if exit_val is None:
            issues.append(Issue("SEC_REVIEW_EXIT", "error", exit_line, None, "Contract Review omits '- Exit:' / '- Exit and basis:'."))
        else:
            matched_exit = match_exact_exit(exit_val, allowed_exits)
            if matched_exit is None:
                if stage == "export" and match_exact_exit(exit_val, PREREVIEW_EXITS) == "pending":
                    issues.append(
                        Issue("SEC_EXIT_PENDING", "error", exit_line, None, "Contract Review Exit is 'pending'; cannot export before recording review outcome or 'NOT RUN'.")
                    )
                else:
                    issues.append(
                        Issue(
                            "SEC_EXIT_ENUM",
                            "error",
                            exit_line,
                            None,
                            f"Contract Review Exit '{exit_val[:60]}' must be an exact exit token ({', '.join(allowed_exits)}) followed by optional '— <basis>'.",
                        )
                    )

        if budget_val is None or not budget_val:
            issues.append(
                Issue(
                    "SEC_REVIEW_BUDGET",
                    "error",
                    budget_line,
                    None,
                    "Contract Review must record non-empty '- Budget: <limits or \"no budget supplied\">'.",
                )
            )

        # Seam 2: Round-cap & post-pass re-entry checks
        inferred_round: int | None = None
        if round_pair is not None:
            r_n, r_max = round_pair
            inferred_round = r_n
            if (r_max > 2 or r_n > r_max or r_n > 2) and not cap_override:
                issues.append(
                    Issue(
                        "ROUND_CAP_EXCEEDED",
                        "error",
                        round_line,
                        None,
                        f"Contract Review Round '{r_n}/{r_max}' exceeds the 2-round cap without '- Owner-Cap-Override: <approval ref>'.",
                    )
                )
        elif rev_val:
            m_rev_n = re.match(r"^[`'\"]*(?:r|rev|round[-_\s]*)(\d+)\b", rev_val.strip(), re.IGNORECASE)
            if m_rev_n:
                inferred_round = int(m_rev_n.group(1))
                if inferred_round > 2 and not cap_override:
                    issues.append(
                        Issue(
                            "ROUND_CAP_EXCEEDED",
                            "error",
                            rev_line,
                            None,
                            f"Contract Revision '{rev_val}' exceeds the 2-round cap without '- Owner-Cap-Override: <approval ref>'.",
                        )
                    )

        # Scan sibling `*-r<k>.md` predecessors in contract parent directory so omitting --diff-from cannot hide prior rounds/passes
        context_path = (logical_path if logical_path is not None else contract_path).resolve()
        resolved_contract = contract_path.resolve()
        stem_base = re.sub(r"[-_]r\d+$", "", context_path.stem, flags=re.IGNORECASE)
        sibling_revs: list[tuple[int, Path]] = []
        if context_path.parent.is_dir():
            for sib in context_path.parent.iterdir():
                if sib.suffix.lower() != ".md" or sib.is_symlink():
                    continue
                if sib.resolve() in (context_path, resolved_contract):
                    continue
                msib = re.match(rf"^{re.escape(stem_base)}[-_]r(\d+)$", sib.stem, re.IGNORECASE)
                if msib:
                    sibling_revs.append((int(msib.group(1)), sib))
        sibling_revs.sort(key=lambda x: x[0])
        if sibling_revs and not cap_override:
            max_sib = sibling_revs[-1][0]
            if max_sib >= 2 and (inferred_round is None or inferred_round > 2):
                issues.append(
                    Issue(
                        "ROUND_CAP_EXCEEDED",
                        "error",
                        round_line,
                        None,
                        f"Predecessor sibling '{sibling_revs[-1][1].name}' already reached round {max_sib}; cannot exceed 2 rounds without '- Owner-Cap-Override: <approval ref>'.",
                    )
                )

        pred_path = diff_from if diff_from is not None else (sibling_revs[-1][1] if sibling_revs else None)
        if pred_path is not None and pred_path.is_file() and not pred_path.is_symlink():
            pred_exit = _extract_contract_exit(pred_path.read_text(encoding="utf-8", errors="replace"))
            if pred_exit == "pass" and not amendment_ref:
                issues.append(
                    Issue(
                        "POST_PASS_REENTRY",
                        "error",
                        exit_line,
                        None,
                        f"Predecessor '{pred_path.name}' already exited 'pass'; post-pass contract re-entry is forbidden without '- Amendment: <ID and owner approval ref>'.",
                    )
                )

        matched_curr_exit = match_exact_exit(exit_val, allowed_exits) if exit_val else None
        if matched_curr_exit == "pass":
            for ln_cr, line_cr in cr_lines:
                if PSEUDO_BLOCKER_RE.search(line_cr):
                    issues.append(
                        Issue(
                            "PASS_PSEUDO_BLOCKER",
                            "error",
                            ln_cr,
                            None,
                            "Contract Review exits 'pass' while attaching a 'resolve before DESIGN/BUILD lock' pseudo-blocker; either exit 'needs-revision' or drop non-blocking handoff gates.",
                        )
                    )

    # 2 & 3. SCHEMA + AUTH checks
    if not cards:
        issues.append(Issue("SCHEMA_NO_CARDS", "error", section_start.get("Definition Of Done", 1), None, "No valid criterion cards parsed under Definition Of Done."))

    known_ids = {c.cid for c in cards}
    seen_ids = {c.cid: c.line for c in cards}

    for card in cards:
        for sname, slineno in card.shorthand_fields:
            issues.append(
                Issue(
                    "SCHEMA_SHORTHAND_FIELD",
                    "error",
                    slineno,
                    card.cid,
                    f"Combined/shorthand field '{sname}:' on {card.cid} hides individual field obligations; write each required field explicitly.",
                )
            )
        missing = [f for f in REQUIRED_FIELDS if f not in card.fields or not card.fields[f].strip()]
        if missing:
            issues.append(
                Issue("SCHEMA_MISSING_FIELD", "error", card.line, card.cid, f"Card {card.cid} is missing required field(s): {', '.join(missing)}.")
            )
        if "Authority" in card.fields:
            valid_auth, invalid_auth = parse_authority_strict(card.fields["Authority"])
            if not valid_auth or invalid_auth:
                issues.append(
                    Issue(
                        "AUTH_INVALID",
                        "error",
                        card.field_lines["Authority"],
                        card.cid,
                        f"Card {card.cid} Authority '{card.fields['Authority']}' contains invalid token/prose {invalid_auth}; allowed: agent | gate | grader (with optional simple stage tag).",
                    )
                )
        for fname in ("Expected", "Verify"):
            val = card.fields.get(fname, "")
            if ROW_CACHE_HARD_RE.search(val) and not (locals().get("sprawl_waiver")):
                issues.append(
                    Issue(
                        "SPRAWL_ROW_CACHE_HARD",
                        "error",
                        card.field_lines.get(fname, card.line),
                        card.cid,
                        f"Card {card.cid} '{fname}' caches >=10 inline inventory/row IDs; point to the authoritative plan/inventory file instead (or set '- Owner-Sprawl-Waiver: <ref>').",
                    )
                )
            elif ROW_CACHE_RE.search(val):
                issues.append(
                    Issue(
                        "SPRAWL_ROW_CACHE",
                        "warning",
                        card.field_lines.get(fname, card.line),
                        card.cid,
                        f"Card {card.cid} '{fname}' caches an inline list of >=5 inventory/row IDs; point to the authoritative plan/inventory file instead.",
                    )
                )

    # 4. DAG: Strict `Prerequisites: ID1, ID2.` prefix grammar (fail-loud on prose/malformed prerequisites)
    prereq_edges: dict[str, list[str]] = {c.cid: [] for c in cards}
    for card in cards:
        vtext = card.fields.get("Verify", "")
        v_line = card.field_lines.get("Verify", card.line)
        m_pre = STRICT_PREREQ_PREFIX_RE.match(vtext)
        if m_pre:
            raw_list = m_pre.group("list").strip()
            remainder = vtext[m_pre.end() :]
            if ANY_PREREQ_WORD_RE.search(remainder):
                issues.append(
                    Issue(
                        "DAG_BAD_PREREQ_SYNTAX",
                        "error",
                        v_line,
                        card.cid,
                        f"Card {card.cid} mentions 'prerequisite' outside its leading 'Prerequisites: ID1, ID2.' declaration.",
                    )
                )
            if raw_list.lower() not in ("none", "n/a", "not applicable"):
                targets, bad_tokens = parse_strict_id_items(raw_list)
                for bad_tok in bad_tokens:
                    issues.append(
                        Issue(
                            "DAG_BAD_PREREQ_SYNTAX",
                            "error",
                            v_line,
                            card.cid,
                            f"Card {card.cid} prerequisite token '{bad_tok}' is invalid; use comma-separated criterion IDs ('Prerequisites: U1, Api.').",
                        )
                    )
                for ref_id in targets:
                    if ref_id not in known_ids:
                        issues.append(
                            Issue("DAG_DANGLING_PREREQ", "error", v_line, card.cid, f"Card {card.cid} cites unknown prerequisite ID '{ref_id}'.")
                        )
                    elif ref_id == card.cid:
                        issues.append(
                            Issue("DAG_SELF_DEP", "error", v_line, card.cid, f"Card {card.cid} lists itself as a prerequisite.")
                        )
                    elif ref_id not in prereq_edges[card.cid]:
                        prereq_edges[card.cid].append(ref_id)
        elif ANY_PREREQ_WORD_RE.search(vtext):
            issues.append(
                Issue(
                    "DAG_BAD_PREREQ_SYNTAX",
                    "error",
                    v_line,
                    card.cid,
                    f"Card {card.cid} mentions 'prerequisite' in prose without leading 'Prerequisites: <ID1, ID2 | none>.'.",
                )
            )

        low_out = card.outcome.lower()
        if ("build-stage criteria" in low_out or "all mandatory criteria" in low_out) and f"except {card.cid.lower()}" not in low_out:
            if "build" in card.meta.lower() or not card.meta:
                issues.append(
                    Issue("DAG_SELF_INCLUSION", "error", card.line, card.cid, f"Card {card.cid} assesses 'build-stage/mandatory criteria' without excluding itself ({card.cid}).")
                )

    color: dict[str, int] = {cid: 0 for cid in known_ids}
    stack: list[str] = []

    def dfs(u: str) -> None:
        color[u] = 1
        stack.append(u)
        for v in prereq_edges.get(u, []):
            if color[v] == 1:
                cycle = stack[stack.index(v) :] + [v]
                issues.append(
                    Issue("DAG_CYCLE", "error", seen_ids[u], u, f"Prerequisite cycle detected: {' -> '.join(cycle)}.")
                )
            elif color[v] == 0:
                dfs(v)
        stack.pop()
        color[u] = 2

    for cid in known_ids:
        if color[cid] == 0:
            dfs(cid)

    for card in cards:
        if card.group.lower() == "verification complete":
            vtext = card.fields.get("Verify", "")
            cleaned_v = vtext.replace("`", "").replace("*", "")
            indexed = {exp for exp in expand_id_ranges(cleaned_v) if exp in known_ids}
            for m in re.finditer(r"\b([A-Za-z][A-Za-z0-9_-]*)\b", cleaned_v):
                if m.group(1) in known_ids:
                    indexed.add(m.group(1))
            unindexed = sorted(known_ids - indexed - {card.cid})
            if unindexed:
                issues.append(
                    Issue(
                        "DAG_VC_UNINDEXED",
                        "error",
                        card.field_lines.get("Verify", card.line),
                        card.cid,
                        f"Verification Complete card {card.cid} omits criterion ID(s) from its index: {', '.join(unindexed)}.",
                    )
                )

    # 5. INFERRED: Bijective 1-to-1 pairing `[inferred: <ID>]` <-> `- **<ID>** [inferred]`
    body_inferred_ids: dict[str, int] = {}
    for sec_name, sec_lines in sections.items():
        if sec_name in ("Assumptions", "Contract Review"):
            continue
        for lineno, line in sec_lines:
            keyed_on_line = KEYED_INFERRED_RE.findall(line)
            for kid in keyed_on_line:
                body_inferred_ids.setdefault(kid, lineno)
            scrubbed = KEYED_INFERRED_RE.sub("", line)
            if ANY_INFERRED_RE.search(scrubbed):
                issues.append(
                    Issue(
                        "INFERRED_UNKEYED",
                        "error",
                        lineno,
                        None,
                        "Use keyed '[inferred: <ID>]' (e.g. '[inferred: A1]') so each inference pairs 1-to-1 with an entry in '## Assumptions'.",
                    )
                )

    assumption_ids: dict[str, int] = {}
    for ln, line in sections.get("Assumptions", []):
        if not BULLET_RE.match(line):
            continue
        ma = ASSUMPTION_ROW_RE.match(line)
        if not ma:
            issues.append(
                Issue(
                    "INFERRED_BAD_ROW",
                    "error",
                    ln,
                    None,
                    "Assumption bullet must start with '- **<ID>** [inferred] <claim> ...' or '- [inferred: <ID>] <claim> ...'.",
                )
            )
            continue
        aid = ma.group("id1") or ma.group("id2") or ma.group("id3")
        rest = ma.group("rest")
        if aid in assumption_ids:
            issues.append(
                Issue("INFERRED_DUP_ID", "error", ln, None, f"Duplicate assumption ID '{aid}' in '## Assumptions' (first at line {assumption_ids[aid]}).")
            )
        else:
            assumption_ids[aid] = ln
        low = rest.lower()
        msrc = re.search(r"\bsource:\s*([^.;\n]+)", low)
        minv = re.search(r"\binvalidated\s+if\b[:\s]*([^.;\n]+)", low)
        if not msrc or not msrc.group(1).strip():
            issues.append(Issue("INFERRED_NO_SOURCE", "error", ln, None, f"Assumption '{aid}' omits non-empty 'Source: <derivation>'."))
        if not minv or not minv.group(1).strip():
            issues.append(Issue("INFERRED_NO_INVALIDATOR", "error", ln, None, f"Assumption '{aid}' omits non-empty 'Invalidated if <observation>'."))

    for kid, kline in body_inferred_ids.items():
        if kid not in assumption_ids:
            issues.append(
                Issue("INFERRED_UNPAIRED", "error", kline, None, f"Body marks '[inferred: {kid}]' at line {kline}, but '## Assumptions' has no entry for '{kid}'.")
            )
    for aid, aline in assumption_ids.items():
        if aid not in body_inferred_ids:
            issues.append(
                Issue("INFERRED_ORPHAN", "error", aline, None, f"Assumption '{aid}' at line {aline} is never referenced via '[inferred: {aid}]' in the contract body.")
            )

    # 6. BLOCKERS: Structured `- **<IDs|Adoption>**: <dep> | Resolver: <who> | Clears when: <cond>`
    blocked_files_text: list[str] = []
    blocked_ids: set[str] = set()
    for ln, line in sections.get("Blockers", []):
        if not BULLET_RE.match(line):
            continue
        blocked_files_text.append(line)
        mb = BLOCKER_ROW_RE.match(line)
        if not mb:
            issues.append(
                Issue(
                    "BLOCKER_FORMAT",
                    "error",
                    ln,
                    None,
                    "Blocker bullet must match '- **<Criterion IDs | Adoption>**: <dependency> | Resolver: <owner/name> | Clears when: <condition>'.",
                )
            )
            continue
        targets_raw = mb.group("targets").strip()
        if targets_raw.lower() != "adoption":
            t_ids, bad_t = parse_strict_id_items(targets_raw)
            if bad_t or not t_ids:
                issues.append(Issue("BLOCKER_BAD_TARGET", "error", ln, None, f"Blocker target '{targets_raw}' names neither 'Adoption' nor valid comma-separated criterion IDs."))
            blocked_ids.update(t_ids)
            for tid in t_ids:
                if tid not in known_ids:
                    issues.append(Issue("BLOCKER_UNKNOWN_ID", "error", ln, None, f"Blocker cites unknown criterion ID '{tid}'."))

    blocker_blob = "\n".join(blocked_files_text)

    # A `gate` claims a deterministic rule, so its red/green pair must name the command a cold grader runs.
    for card in cards:
        if card.cid in blocked_ids or "gate" not in parse_authority_strict(card.fields.get("Authority", ""))[0]:
            continue
        pair = card.fields.get("Verify", "") + "\n" + card.fields.get("Edge/negative", "")
        if not INLINE_CODE_RE.search(pair):
            issues.append(
                Issue(
                    "GATE_NO_EXECUTABLE",
                    "warning",
                    card.field_lines.get("Verify", card.line),
                    card.cid,
                    f"Card {card.cid} claims Authority 'gate' but Verify and Edge/negative name no backticked command, script, or test; name it, use 'grader', or list the card under ## Blockers.",
                )
            )

    # A `gate` passes on its command alone; a Verify that names a second evaluator may also need `grader`.
    for card in cards:
        authorities = parse_authority_strict(card.fields.get("Authority", ""))[0]
        if "gate" not in authorities or "grader" in authorities:
            continue
        m_hybrid = HYBRID_GRADER_RE.search(card.fields.get("Verify", ""))
        if m_hybrid:
            issues.append(
                Issue(
                    "HYBRID_GATE_AUTHORITY",
                    "warning",
                    card.field_lines.get("Verify", card.line),
                    card.cid,
                    f"Card {card.cid} claims Authority 'gate' alone but Verify names '{m_hybrid.group(0)}'; if that judgment decides any part of the card, list 'gate, grader' or split the card.",
                )
            )

    def _norm_decl_path(p: str) -> str:
        c = p.rstrip(".,;:")
        if c.startswith("W/"):
            c = c[2:]
        return os.path.normpath(c)

    # 7. REF: Explicit-role referent resolution using exact normalized paths (never bare basenames!)
    declared_deliverables: set[str] = set()
    for _, line in sections.get("Definition Of Done", []):
        if re.match(r"^(?:-\s+)?\*{0,2}Deliverables?\*{0,2}\s*:", line, re.IGNORECASE):
            for cm in INLINE_CODE_RE.finditer(line):
                for p in extract_code_span_paths(cm.group(1), include_outputs=True):
                    declared_deliverables.add(_norm_decl_path(p))

    for card in cards:
        val = card.fields.get("Evidence", "")
        for cm in INLINE_CODE_RE.finditer(val):
            for p in extract_code_span_paths(cm.group(1), include_outputs=True):
                declared_deliverables.add(_norm_decl_path(p))

    checked_paths = 0
    seen_unresolved: set[tuple[int, str]] = set()

    def _check_input_referent(lineno: int, cid: str | None, cand: str) -> None:
        nonlocal checked_paths
        if _norm_decl_path(cand) in declared_deliverables:
            return
        checked_paths += 1
        if not resolve_candidate_path(cand, ws_index):
            base_cand = Path(cand).name
            if base_cand in blocker_blob or cand in blocker_blob:
                if (lineno, cand) not in seen_unresolved:
                    seen_unresolved.add((lineno, cand))
                    issues.append(
                        Issue("REF_PLANNED_BLOCKED", "warning", lineno, cid, f"Input referent `{cand}` is absent on disk (declared under ## Blockers).")
                    )
            elif (lineno, cand) not in seen_unresolved:
                seen_unresolved.add((lineno, cand))
                issues.append(
                    Issue("REF_UNRESOLVED", "error", lineno, cid, f"Unresolved input/script referent `{cand}` (not found in repo/work root, not a declared deliverable, and not in ## Blockers).")
                )

    for lineno, line in sections.get("Context", []):
        for cm in INLINE_CODE_RE.finditer(line):
            for cand in extract_code_span_paths(cm.group(1), include_outputs=True):
                _check_input_referent(lineno, None, cand)

    for card in cards:
        for in_field, inc_out in (("Basis", True), ("Verify", False)):
            val = card.fields.get(in_field, "")
            fline = card.field_lines.get(in_field, card.line)
            for cm in INLINE_CODE_RE.finditer(val):
                for cand in extract_code_span_paths(cm.group(1), include_outputs=inc_out):
                    _check_input_referent(fline, card.cid, cand)

    # 8. SPRAWL & optional DELTA
    word_count = len(raw_text.split())
    mandatory_count = sum(1 for c in cards if c.tier == "mandatory")
    if word_count > hard_max_words and not (locals().get("sprawl_waiver")):
        issues.append(
            Issue(
                "SPRAWL_WORDS_HARD",
                "error",
                1,
                None,
                f"Contract is {word_count} words (>{hard_max_words} hard ceiling). Caching design/test internals causes review non-convergence; point to external sources, split independently verifiable subsystems into child contracts under a parent wiring contract, or record '- Owner-Sprawl-Waiver: <ref>'.",
            )
        )
    elif word_count > max_words:
        issues.append(
            Issue(
                "SPRAWL_WORDS",
                "warning",
                1,
                None,
                f"Contract is {word_count} words (>{max_words} word budget). Likely caching design/test internals instead of citing sources.",
            )
        )

    delta_info = None
    if diff_from is not None:
        delta_info = compute_delta_summary(diff_from.read_text(encoding="utf-8"), raw_text, cards, dod_framing)

    errors = [i for i in issues if i.severity == "error"]
    warnings = [i for i in issues if i.severity == "warning"]
    res = {
        "file": str(contract_path),
        "stage": stage,
        "ok": len(errors) == 0,
        "words": word_count,
        "lines": len(all_lines),
        "cards": len(cards),
        "mandatory_cards": mandatory_count,
        "checked_paths": checked_paths,
        "error_count": len(errors),
        "warning_count": len(warnings),
        "issues": [asdict(i) for i in issues],
    }
    if delta_info is not None:
        res["delta"] = delta_info
    return res


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("contracts", nargs="+", type=Path, help="Markdown contract file(s) to check.")
    parser.add_argument("--repo-root", type=Path, default=Path.cwd(), help="Repository root for path resolution.")
    parser.add_argument("--work-root", type=Path, default=None, help="Optional secondary work directory (e.g. W).")
    parser.add_argument("--max-words", type=int, default=2500, help="Word-count sprawl warning threshold.")
    parser.add_argument("--stage", choices=("pre-review", "export"), default="export", help="Allow Exit: pending only at pre-review.")
    parser.add_argument("--diff-from", type=Path, default=None, help="Prior contract revision to compute <=30%% delta eligibility.")
    parser.add_argument("--logical-path", type=Path, default=None, help="Logical contract path used for sibling predecessor discovery when checking a snapshot copy.")
    parser.add_argument("--json", action="store_true", help="Emit JSON output.")
    args = parser.parse_args()

    results = [
        check_contract(
            c,
            args.repo_root.resolve(),
            args.work_root.resolve() if args.work_root else None,
            args.max_words,
            args.stage,
            args.diff_from.resolve() if args.diff_from else None,
            logical_path=args.logical_path.resolve() if args.logical_path else None,
        )
        for c in args.contracts
    ]
    if args.json:
        print(json.dumps(results if len(results) > 1 else results[0], indent=2))
    else:
        for res in results:
            status = "PASS" if res["ok"] else "FAIL"
            print(
                f"[{status}] {Path(res['file']).name} [stage={res['stage']}] ({res['words']} words, {res['cards']} cards, "
                f"{res['checked_paths']} input referents checked, {res['error_count']} errors, {res['warning_count']} warnings)"
            )
            if "delta" in res:
                d = res["delta"]
                print(
                    f"  DELTA   changed={d['changed_count']}/{d['union_count']} ({d['delta_ratio']*100:.1f}%), "
                    f"grading_changed={d['grading_changed']} -> round2_mode={d['recommended_round2_mode']}"
                )
            for iss in res["issues"]:
                loc = f"L{iss['line']}" + (f" ({iss['card']})" if iss["card"] else "")
                print(f"  {iss['severity'].upper():7s} {iss['code']:24s} {loc:14s} {iss['message']}")
    return 0 if all(r["ok"] for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
