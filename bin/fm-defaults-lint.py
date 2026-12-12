#!/usr/bin/env python3
"""fm-defaults-lint.py - block unratified agent-set operational defaults in diffs.

Enforces the owner rule (data/captain.md, 2026-12-06): agent-set defaults that
stop work, cap retries/rounds/concurrency, set timeouts/ceilings/back-offs, or
gate flows behind opt-in defaults are void until the owner rules.

Runs in diff-ratchet mode against --base (the merge-base) so existing legacy
lines do not explode while EVERY added or modified default line must either:
  1. match an owner-set or owner-approved entry (file, name, normalized value)
     in docs/defaults/registry.json with non-empty owner_quote and ISO date, OR
  2. carry an inline exception comment on the same or preceding line:
     defaults-lint: allow reason=<...> expires=<YYYY-MM-DD> approved-by=<human>
     whose expiry date has not passed.

Also validates docs/defaults/registry.json itself for schema integrity.

Usage:
  fm-defaults-lint.py [--root DIR] [--base REF] [--head REF]
                      [--registry PATH] [--today YYYY-MM-DD] [--json]

Exit: 0 clean; 1 unratified default or invalid registry; 2 usage/git error.
"""
import argparse
import datetime
import json
import os
import re
import subprocess
import sys

RUNTIME_PREFIXES = ("bin/", ".github/workflows/")
RUNTIME_EXACT = {".no-mistakes.yaml"}
CODE_EXTS = {".sh", ".bash", ".py", ".ts", ".js", ".mjs", ".yml", ".yaml", ".pl"}

SENSITIVE_NAME = re.compile(
    r"(?:^|_)(?:MAX|MIN|LIMIT|CAP|CEILING|TIMEOUT|RETRY|BACKOFF|INTERVAL|"
    r"SLOTS|ROUNDS|BUDGET|CONCURRENCY|INFLIGHT|TTL|DEADLINE|SECS|SECONDS|"
    r"MINUTES|FLOOR|THRESHOLD|PROTECTED)(?:$|_)",
    re.I,
)

PY_ENV_GET = re.compile(
    r"""(?:os\.environ\.get|os\.getenv|positive_override)\(\s*['"]([A-Z][A-Z0-9_]+)['"]\s*,\s*([^,\)]+)"""
)
SH_VAR_DEFAULT = re.compile(r"\$\{([A-Z][A-Z0-9_]+):-([^}]+)\}")
CONST_ASSIGN = re.compile(
    r"^\s*(?:export\s+|readonly\s+|local\s+)?([A-Z][A-Z0-9_]{2,})\s*=\s*(.+?)\s*$"
)
YAML_TIMEOUT = re.compile(r"^\s*timeout-minutes\s*:\s*([0-9]+)\b")
YAML_NM_KNOB = re.compile(
    r"^\s*(protected_paths|max_rounds|rerun_transient|ci_timeout|max_changed_lines)\s*:\s*(.*)$"
)
ARITH_EXPR = re.compile(r"^[0-9]+(?:\s*[*+-]\s*[0-9]+)*$")
ALLOW_INLINE = re.compile(
    r"defaults-lint:\s*allow\s+reason=(\S+.*?)\s+expires=(\d{4}-\d{2}-\d{2})\s+approved-by=([A-Za-z0-9._-]+)"
)
YAML_TOP_KEY = re.compile(r"^([A-Za-z0-9_-]+)\s*:")
YAML_JOB_KEY = re.compile(r"^  ([A-Za-z0-9_-]+)\s*:")
YAML_JOB_PROP = re.compile(r"^    ([A-Za-z0-9_-]+)\s*:")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


def normalize_value(raw):
    text = (raw or "").strip()
    text = re.split(r"\s+#", text, maxsplit=1)[0].strip()
    text = text.rstrip(",;)")
    if (len(text) >= 2) and ((text[0] == text[-1]) and text[0] in ("'", '"')):
        text = text[1:-1].strip()
    if ARITH_EXPR.match(text):
        try:
            # Safe arithmetic over integers and * + - only (validated by ARITH_EXPR).
            return str(eval(text, {"__builtins__": {}}, {}))
        except Exception:
            return text
    return text


def is_runtime_path(rel):
    if rel in RUNTIME_EXACT:
        return True
    if any(rel.startswith(p) for p in RUNTIME_PREFIXES):
        _, ext = os.path.splitext(rel)
        return ext in CODE_EXTS
    return False


def is_comment_line(rel, line):
    s = line.strip()
    if not s:
        return True
    if rel.endswith((".ts", ".js", ".mjs")):
        return s.startswith(("//", "/*", "*"))
    return s.startswith("#")


def validate_registry(root, registry_path):
    errors = []
    index = {}
    if not os.path.isfile(registry_path):
        return [f"REGISTRY_ERROR {registry_path}: defaults registry missing"], index
    try:
        doc = json.load(open(registry_path, encoding="utf-8"))
    except (OSError, ValueError) as exc:
        return [f"REGISTRY_ERROR {registry_path}: unreadable JSON: {exc}"], index

    if not isinstance(doc, dict) or doc.get("schema_version") != 1 or not isinstance(doc.get("defaults"), list):
        return [f"REGISTRY_ERROR {registry_path}: requires schema_version=1 and defaults list"], index

    seen_ids = set()
    for idx, entry in enumerate(doc["defaults"]):
        if not isinstance(entry, dict):
            errors.append(f"REGISTRY_ERROR entry[{idx}]: must be an object")
            continue
        eid = str(entry.get("id") or "").strip()
        rel = str(entry.get("file") or "").strip()
        name = str(entry.get("name") or "").strip()
        val = str(entry.get("value") if entry.get("value") is not None else "").strip()
        prov = str(entry.get("provenance") or "").strip()
        quote = str(entry.get("owner_quote") or "").strip()
        date = str(entry.get("owner_date") or "").strip()
        if not eid or eid in seen_ids:
            errors.append(f"REGISTRY_ERROR entry[{idx}]: missing or duplicate id '{eid}'")
        else:
            seen_ids.add(eid)
        if not rel or not name or not val:
            errors.append(f"REGISTRY_ERROR {eid or idx}: file, name, and value are required")
            continue
        if prov not in ("owner-set", "owner-approved"):
            errors.append(f"REGISTRY_ERROR {eid}: provenance must be 'owner-set' or 'owner-approved', got '{prov}'")
        if len(quote) < 3:
            errors.append(f"REGISTRY_ERROR {eid}: owner_quote is required")
        if not DATE_RE.match(date):
            errors.append(f"REGISTRY_ERROR {eid}: owner_date must be YYYY-MM-DD, got '{date}'")
        if not os.path.isfile(os.path.join(root, rel)):
            errors.append(f"REGISTRY_ERROR {eid}: file '{rel}' does not exist")
        ctx = str(entry.get("context") or "").strip()
        if ctx and not re.match(r"^[A-Za-z0-9._-]+$", ctx):
            errors.append(f"REGISTRY_ERROR {eid}: context must match [A-Za-z0-9._-]+, got '{ctx}'")
        key = (rel, name, ctx)
        norm_val = normalize_value(val)
        if key in index:
            errors.append(f"REGISTRY_ERROR {eid}: duplicate registration for {rel} {name}" + (f" context={ctx}" if ctx else ""))
        else:
            index[key] = norm_val
    by_pair = {}
    for rel, name, ctx in index:
        by_pair.setdefault((rel, name), set()).add(bool(ctx))
    for (rel, name), kinds in sorted(by_pair.items()):
        if len(kinds) > 1:
            errors.append(
                f"REGISTRY_ERROR {rel} {name}: cannot mix context-scoped and unscoped registrations for the same file and name"
            )
    return errors, index


def extract_defaults_from_line(rel, line):
    """Return list of (name, normalized_value) operational defaults introduced by line."""
    if is_comment_line(rel, line):
        return []
    found = []
    seen = set()

    def add(name, raw_val):
        val = normalize_value(raw_val)
        if not val:
            return
        if (name, val) not in seen:
            seen.add((name, val))
            found.append((name, val))

    if rel.startswith(".github/workflows/"):
        m = YAML_TIMEOUT.match(line)
        if m:
            add("timeout-minutes", m.group(1))
        return found

    if rel == ".no-mistakes.yaml":
        m = YAML_NM_KNOB.match(line)
        if m:
            val = m.group(2).strip() or "configured"
            add(m.group(1), val)
        return found

    # Python env-var defaults: os.environ.get("FM_...", "3") / positive_override(...)
    for m in PY_ENV_GET.finditer(line):
        var, default_expr = m.group(1), m.group(2).strip()
        if SENSITIVE_NAME.search(var):
            # Ignore empty/None/0-off sentinel unless explicitly numeric > 0 or non-empty default
            norm = normalize_value(default_expr)
            if norm not in ("", "None", "null"):
                add(var, norm)

    # Shell ${VAR:-default}
    for m in SH_VAR_DEFAULT.finditer(line):
        var, default_expr = m.group(1), m.group(2).strip()
        if SENSITIVE_NAME.search(var):
            norm = normalize_value(default_expr)
            if norm and not norm.startswith("$"):
                add(var, norm)

    # Top-level / constant assignment: NAME = <numeric/arithmetic literal>
    m = CONST_ASSIGN.match(line)
    if m and not found:
        name, rhs = m.group(1), m.group(2).strip()
        if SENSITIVE_NAME.search(name):
            rhs_clean = re.split(r"\s+#", rhs, maxsplit=1)[0].strip()
            if ARITH_EXPR.match(rhs_clean):
                norm = normalize_value(rhs_clean)
                if norm != "0":
                    add(name, norm)
    return found


def added_lines_from_git(root, base_ref, head_ref):
    """Return list of (rel, lineno, line_text, prev_line_text) for added lines in diff."""
    cmd = ["git", "-C", root, "diff", "-U1", "--no-color", "--no-ext-diff", "--no-prefix"]
    if head_ref:
        cmd.append(f"{base_ref}..{head_ref}")
    else:
        cmd.append(base_ref)
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        print(f"fm-defaults-lint: git diff failed: {proc.stderr.strip()}", file=sys.stderr)
        sys.exit(2)

    results = []
    current_file = None
    cur_line = 0
    prev_text = ""
    for raw in proc.stdout.splitlines():
        if raw.startswith("+++ "):
            current_file = None if raw == "+++ /dev/null" else raw[4:]
            prev_text = ""
            continue
        if raw.startswith("@@ ") and current_file is not None:
            m = re.search(r"\+(\d+)(?:,(\d+))?", raw)
            cur_line = int(m.group(1)) if m else 1
            prev_text = ""
            continue
        if current_file is None or not is_runtime_path(current_file):
            continue
        if raw.startswith("+") and not raw.startswith("+++"):
            text = raw[1:]
            results.append((current_file, cur_line, text, prev_text))
            prev_text = text
            cur_line += 1
        elif raw.startswith(" "):
            prev_text = raw[1:]
            cur_line += 1
        elif raw.startswith("-"):
            continue

    # Also scan untracked runtime files when checking the working tree (head_ref is None).
    if not head_ref:
        untracked = subprocess.run(
            ["git", "-C", root, "ls-files", "--others", "--exclude-standard"],
            capture_output=True, text=True,
        )
        if untracked.returncode == 0:
            for rel in untracked.stdout.splitlines():
                if not rel or not is_runtime_path(rel):
                    continue
                full = os.path.join(root, rel)
                if not os.path.isfile(full):
                    continue
                try:
                    lines = open(full, encoding="utf-8", errors="replace").read().splitlines()
                except OSError:
                    continue
                prev = ""
                for idx, text in enumerate(lines, 1):
                    results.append((rel, idx, text, prev))
                    prev = text
    return results


def inline_exception_valid(line, prev_line, today_str):
    for candidate in (line, prev_line):
        m = ALLOW_INLINE.search(candidate or "")
        if m:
            expires = m.group(2)
            if expires >= today_str:
                return True, ""
            return False, f"inline defaults-lint exception expired on {expires}"
    return False, ""


def resolve_default_base(root):
    for candidate in ("origin/main", "main"):
        p = subprocess.run(
            ["git", "-C", root, "rev-parse", "--verify", "--quiet", f"{candidate}^{{commit}}"],
            capture_output=True, text=True,
        )
        if p.returncode == 0:
            mb = subprocess.run(["git", "-C", root, "merge-base", candidate, "HEAD"], capture_output=True, text=True)
            if mb.returncode == 0:
                return mb.stdout.strip()
    return None


def load_file_lines(root, rel, head_ref=None):
    if head_ref:
        p = subprocess.run(
            ["git", "-C", root, "show", f"{head_ref}:{rel}"],
            capture_output=True, text=True,
        )
        if p.returncode == 0:
            return p.stdout.splitlines()
    full = os.path.join(root, rel)
    try:
        with open(full, encoding="utf-8") as fh:
            return fh.read().splitlines()
    except OSError:
        return []


def yaml_workflow_context(lines, lineno):
    """Derive structural GitHub Actions workflow path (e.g. jobs.<id> or jobs.<id>.steps) at 1-based lineno."""
    if not lines or lineno < 1 or lineno > len(lines):
        return ""
    top = ""
    job_id = ""
    job_prop = ""
    limit = min(lineno, len(lines))
    for idx in range(limit):
        raw = lines[idx]
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        m_top = YAML_TOP_KEY.match(raw)
        if m_top:
            top = m_top.group(1)
            job_id = ""
            job_prop = ""
            continue
        if top != "jobs":
            continue
        m_job = YAML_JOB_KEY.match(raw)
        if m_job:
            job_id = m_job.group(1)
            job_prop = ""
            continue
        if not job_id:
            continue
        m_prop = YAML_JOB_PROP.match(raw)
        if m_prop:
            job_prop = m_prop.group(1)
    target = lines[lineno - 1]
    indent = len(target) - len(target.lstrip(" "))
    if top == "jobs" and job_id:
        if job_prop == "steps" and indent >= 6:
            return f"jobs.{job_id}.steps"
        if indent == 4:
            return f"jobs.{job_id}"
    return ""


def main(argv):
    parser = argparse.ArgumentParser(description="Enforce owner ratification for operational defaults in diffs.")
    parser.add_argument("--root", default=os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")))
    parser.add_argument("--base", default="", help="Base git ref for diff ratchet (default: merge-base with origin/main)")
    parser.add_argument("--head", default="", help="Optional head git ref (default: working tree)")
    parser.add_argument("--registry", default="", help="Path to defaults registry JSON")
    parser.add_argument("--today", default=datetime.date.today().isoformat(), help="Override current date (YYYY-MM-DD)")
    parser.add_argument("--json", action="store_true", help="Emit JSON output")
    args = parser.parse_args(argv)

    root = os.path.abspath(args.root)
    registry_path = args.registry or os.path.join(root, "docs", "defaults", "registry.json")
    base_ref = args.base or resolve_default_base(root)
    if not base_ref:
        print("fm-defaults-lint: unable to resolve base ref; pass --base <git-ref>", file=sys.stderr)
        return 2

    reg_errors, reg_index = validate_registry(root, registry_path)
    violations = []
    for err in reg_errors:
        violations.append({"kind": "registry", "message": err})

    added = added_lines_from_git(root, base_ref, args.head or None)
    file_cache = {}
    checked = 0
    for rel, lineno, line, prev_line in added:
        entries = extract_defaults_from_line(rel, line)
        for name, val in entries:
            checked += 1
            exc_ok, exc_err = inline_exception_valid(line, prev_line, args.today)
            if exc_ok:
                continue
            scoped_contexts = sorted(c for (r, n, c) in reg_index if r == rel and n == name and c)
            ctx = ""
            if scoped_contexts and rel.startswith(".github/workflows/") and rel.endswith((".yml", ".yaml")):
                if rel not in file_cache:
                    file_cache[rel] = load_file_lines(root, rel, args.head or None)
                ctx = yaml_workflow_context(file_cache[rel], lineno)
            reg_val = reg_index.get((rel, name, ctx))
            if reg_val is not None and reg_val == val:
                continue
            if exc_err:
                detail = exc_err
            elif reg_val is not None:
                ctx_note = f" (structural context '{ctx}')" if ctx else ""
                detail = (
                    f"value '{val}' differs from owner-ratified value '{reg_val}'{ctx_note} in docs/defaults/registry.json; "
                    f"obtain owner approval for the new value and update docs/defaults/registry.json"
                )
            elif scoped_contexts:
                detail = (
                    f"structural location '{ctx or '(top-level)'}' in {rel} for {name}={val} is not among owner-ratified "
                    f"contexts {scoped_contexts} in docs/defaults/registry.json"
                )
            else:
                detail = (
                    "agent-set default is not owner-ratified in docs/defaults/registry.json; "
                    "remove the cap/limit or obtain the owner's ruling and register "
                    "{id, file, name, value, provenance, owner_quote, owner_date} in docs/defaults/registry.json"
                )
            violations.append({
                "kind": "unratified_default",
                "file": rel,
                "line": lineno,
                "name": name,
                "value": val,
                "message": f"UNRATIFIED_DEFAULT {rel}:{lineno} {name}={val}: {detail}",
            })

    if args.json:
        print(json.dumps({
            "checked": checked,
            "registered": len(reg_index),
            "violations": violations,
            "ok": not violations,
        }, indent=2, sort_keys=True))
    else:
        for v in violations:
            print(v["message"])
        print(f"DEFAULTS_LINT checked={checked} registered={len(reg_index)} violations={len(violations)}")

    if violations:
        print(
            f"fm-defaults-lint: refused: {len(violations)} unratified or invalid default(s); "
            "remove agent-set caps/limits or record owner ratification in docs/defaults/registry.json.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
