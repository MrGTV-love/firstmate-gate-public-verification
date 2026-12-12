#!/usr/bin/env python3
"""Run one independent exact-head review for bin/fm-pr-auto-review.py in a clean scratch directory.

Usage, the lane's argv: fm-review-runner.py <review-dir> <pr-url> <head> <diff-file> <repo-root> <model>
Standalone non-PR mode: fm-review-runner.py --dod <DOD-ID> --target <commit-or-tree-sha>
  [--repo <repo-root>] [--base <ref>] [--model <model>] [--author-families <csv>]
  [--evidence-dir <dir>] [--review-dir <dir>] [--scope home|repo] [--registry <path>]
  [--override-reason <text>] [--pr-url <url>] [--v3-evidence-receipt-sha <sha>]
  [--round <n>] [--repair-lane]

This is the tracked runner a home opts in to by naming its absolute path in FM_REVIEW_RUNNER or
config/review-runner; the lane never runs it unasked. FM_HOME names the home, and FM_CONFIG_OVERRIDE its config directory, as the lane passes them.

The reader's harness and effort come from the model's entry in the one rule of config/crew-dispatch.json
whose `when` starts with "Isolated independent quality review", its `use` entries and then its `fallback`
entries. Only the harnesses in HARNESSES run a read: any other harness, a model the rule does not name, or a
missing tracked skill or rubric exits 2 before anything launches, and the lane then asks its next model.

The read runs in a fresh scratch directory outside the home directory, under TMPDIR or else /tmp, since
Claude reads a parent directory's .claude/ as project instructions. It holds contract.md, the diff, ci-evidence.md,
closure-diff.patch when the pack has one, review-rubric.md (docs/review-rubric.md), report-format.md,
the tracked skills/assess-done-and-grade staged at .claude/skills/assess-done-and-grade with its sibling
.claude/skills/define-done-and-grading/OPERATIONAL-BOUNDARIES.md, so the skill's relative link resolves,
source/ (a clean read-only tree export of exact <head> when reachable in <repo-root> or the task worktree),
and any readable task evidence (records.md or report.md from data/<task>/ under FM_HOME or the review pack).
report-format.md is the exact report shape the lane accepts, listing the Definition Of Done ids from the
pack's dod-items.txt. Every staged file is written read-only from the bytes read once from the pack and the
tracked checkout, the staged directories and source/ tree are read-only, and the runner keeps each file's sha256;
only the scratch root stays writable, for review.md. The harness starts there in a new session with an allow-listed
environment (no GIT_* variable, no proxy setting that carries user:password@, and no credential the harness
does not read from its own login), a fixed read-only tool list with no shell, subagent, web or other-model tool, and never
with --add-dir:
  claude: launched through fm_claude_launcher_select (config/claude-launcher) in print mode with
          --setting-sources project,local, so no user-level skill, setting, rule or CLAUDE.md loads, and a
          --session-id this runner chooses, so its session record is <claude config>/projects/*/<id>.jsonl.
  omp:    print mode with --session-dir in this runner's temporary directory, .omp/fm-no-helpers-overlay.yml,
          an overlay that empties the model's fallback chain, no extensions, rules or context files, and
          --skills assess-done-and-grade; omp finds the staged copy through its .claude/skills discovery.
When FM_REVIEW_RUNNER_TIMEOUT is set to a positive number of seconds, a run past it is killed and exits 124; unset runs unbounded.

Skill receipt, checked before anything else once the harness exits: every staged file must still hash to the
bytes the runner wrote, the reader must have loaded assess-done-and-grade through the harness's skill
mechanism (claude's Skill tool, omp's read of skill://assess-done-and-grade), and the session record must show
every such load resolved to the staged copy. A changed or removed staged file, or a load of any other copy
such as a user-level one, is no receipt. The hashes are taken once the harness exits, so a file changed and
restored mid-read is not seen; the read-only modes make that a deliberate act. Without a receipt the runner
keeps no report and exits 3, so the lane burns the model and nothing is recorded, a FAIL included.
With a receipt, the runner prints `skill-receipt-sha256: <sha256>` for the kept session record and one
`served-model: <model>` line on stdout for each model that served
any main-chain assistant entry of the session record, ignoring the harness's own `<synthetic>` entries
whatever provider they carry; an entry with no model, or a record line that is not a JSON object (a
cut-off write included), leaves the models unknown and prints no served-model line. It copies the reader's review.md to
<review-dir>/review.md and exits with the harness's status. Whenever a session record
exists it is kept as <review-dir>/session-record.jsonl, so the receipt can be checked again. The harness's own output
goes to stderr, never stdout, so it cannot print a served-model or skill-receipt-sha256 line.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import uuid

BIN = Path(__file__).resolve().parent
REPO = BIN.parent
SKILL = "assess-done-and-grade"
SKILL_FILES = {f".claude/skills/{SKILL}/SKILL.md": REPO / "skills" / SKILL / "SKILL.md",
               ".claude/skills/define-done-and-grading/OPERATIONAL-BOUNDARIES.md":
                   REPO / "skills" / "define-done-and-grading" / "OPERATIONAL-BOUNDARIES.md"}
RUBRIC = REPO / "docs" / "review-rubric.md"
CONSTITUTION = REPO / "docs" / "cold-verifier-constitution.md"
DOD_REGISTRY = BIN / "fm-dod-registry.py"
EMPTY_TREE_SHA1 = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
TOOLS = ("Read", "Write", "Edit", "Glob", "Grep", "Skill")
SHELL_TOOLS = frozenset({"bash", "shell", "exec", "pwsh", "run_command"})
KEEP_ENV = ("HOME", "PATH", "USER", "LOGNAME", "SHELL", "LANG", "LC_ALL", "LC_CTYPE", "TMPDIR", "TZ",
            "XDG_CONFIG_HOME", "TEAMCLAUDE_CONFIG", "CLAUDE_CONFIG_DIR", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
            "https_proxy", "http_proxy", "no_proxy", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS")
# A proxy URL can carry user:password@; the TeamClaude launcher sets its own proxy over these, omp uses them as given.
PROXY_ENV = ("HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy")
TIMEOUT = int(os.environ.get("FM_REVIEW_RUNNER_TIMEOUT", "") or 0)
HEX_SHA = re.compile(r"[0-9a-fA-F]{40}|[0-9a-fA-F]{64}")
TASK_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")


class Refused(Exception):
    """A reason this runner launches nothing."""


def load_lane():
    spec = importlib.util.spec_from_file_location("fm_pr_auto_review", BIN / "fm-pr-auto-review.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def reader_entry(lane, home, model):
    """The reader rule's entry for model: its harness and effort."""
    try:
        rules = json.loads((home.config / "crew-dispatch.json").read_text(encoding="utf-8")).get("rules", [])
    except (OSError, ValueError, AttributeError):
        raise Refused("config/crew-dispatch.json is unreadable")
    matching = [r for r in rules if isinstance(r, dict) and str(r.get("when", "")).startswith(lane.RULE_PREFIX)]
    if len(matching) != 1:
        raise Refused(f"config/crew-dispatch.json has {len(matching)} rules for '{lane.RULE_PREFIX}', not exactly one")
    for tier in ("use", "fallback"):
        for entry in matching[0].get(tier) or []:
            if isinstance(entry, dict) and entry.get("model") == model:
                return entry
    raise Refused(f"the review rule names no entry for {model}")


def read_jsonl(path):
    """(entries, complete): every JSON object line of the record, complete False when any line is not one."""
    entries, complete = [], True
    try:
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                if not line.strip():
                    continue
                try:
                    entry = json.loads(line)
                except ValueError:
                    entry = None
                if isinstance(entry, dict):
                    entries.append(entry)
                else:
                    complete = False
    except (OSError, UnicodeError):
        return None, False
    return entries, complete


def served_name(model, provider=None):
    """The model's name, None when the entry names no usable model, or "" for the harness's own <synthetic> entry."""
    if model == "<synthetic>":
        return ""
    if not isinstance(model, str) or not model.strip() or not (provider is None or isinstance(provider, str) and provider.strip()):
        return None
    return f"{provider}/{model}" if provider else model


def served_models(names):
    """The set of real model names, or None when any entry's model is unknown."""
    names = list(names)
    return None if None in names else {name for name in names if name}


def same_path(a, b, base=None):
    target = os.path.join(base, a) if base is not None and not os.path.isabs(a) else a
    return os.path.realpath(target) == os.path.realpath(b)


class Claude:
    load = "load the assess-done-and-grade skill with your Skill tool"
    skill_root = ".claude/skills"
    loads_file = False

    def __init__(self, home, run_dir):
        self.home = home
        self.session = str(uuid.uuid4())

    def command(self, scratch, model, effort, prompt):
        select = ('. "$1/fm-config-inherit-lib.sh" && . "$1/fm-claude-launcher-lib.sh" && '
                  'fm_claude_launcher_select "$2"')
        chosen = subprocess.run(["bash", "-c", select, "fm-review-runner", str(BIN), str(self.home.config)],
                                capture_output=True, text=True, check=False, env=clean_env())
        launcher = chosen.stdout.strip()
        if chosen.returncode != 0 or not launcher:
            raise Refused(f"no Claude launcher: {chosen.stderr.strip()[-300:]}")
        tools = ",".join(TOOLS)
        return ([launcher, "-p", prompt, "--model", model, *(["--effort", effort] if effort else []),
                 "--session-id", self.session, "--setting-sources", "project,local", "--tools", tools,
                 "--allowed-tools", tools, "--output-format", "text"], clean_env())

    def record(self, output=""):
        root = Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude") / "projects"
        found = sorted(root.glob(f"*/{self.session}.jsonl"))
        return found[0] if len(found) == 1 else None

    @staticmethod
    def loads(entries):
        """Every directory the record shows a Skill tool call loading assess-done-and-grade from; a failed call names none."""
        calls = set()
        for entry in entries:
            message = entry.get("message") or {}
            if entry.get("type") != "assistant" or entry.get("isSidechain") or not isinstance(message.get("content"), list):
                continue
            for block in message["content"]:
                if (isinstance(block, dict) and block.get("type") == "tool_use" and block.get("name") == "Skill"
                        and str((block.get("input") or {}).get("skill", "")).split(":")[-1] == SKILL):
                    calls.add(block.get("id"))
        paths = []
        for entry in entries:
            if entry.get("type") != "user" or entry.get("sourceToolUseID") not in calls:
                continue
            content = (entry.get("message") or {}).get("content")
            texts = [content] if isinstance(content, str) else [b.get("text", "") for b in content or [] if isinstance(b, dict)]
            for text in texts:
                if isinstance(text, str) and text.startswith("Base directory for this skill: "):
                    paths.append(text.splitlines()[0].split(": ", 1)[1].strip())
        return paths

    @staticmethod
    def served(entries):
        return served_models(served_name((e.get("message") or {}).get("model")) for e in entries
                             if e.get("type") == "assistant" and not e.get("isSidechain"))

    @staticmethod
    def shell_calls(entries):
        blocked_ids = set()
        for entry in entries:
            if entry.get("type") != "user":
                continue
            content = (entry.get("message") or {}).get("content")
            if not isinstance(content, list):
                continue
            for block in content:
                if not isinstance(block, dict) or block.get("type") != "tool_result" or not block.get("is_error"):
                    continue
                text = str(block.get("content") or "").strip()
                if text.startswith("<tool_use_error>") and ("No such tool available:" in text or "disabled for this session" in text):
                    tid = block.get("tool_use_id")
                    if tid:
                        blocked_ids.add(tid)
        found = []
        for entry in entries:
            message = entry.get("message") or {}
            if entry.get("type") != "assistant" or not isinstance(message.get("content"), list):
                continue
            for block in message["content"]:
                if (isinstance(block, dict) and block.get("type") == "tool_use"
                        and str(block.get("name", "")).lower() in SHELL_TOOLS
                        and block.get("id") not in blocked_ids):
                    found.append(str(block.get("name")))
        return found


class Omp:
    load = f"read skill://{SKILL}"
    skill_root = ".claude/skills"
    loads_file = True

    def __init__(self, home, run_dir):
        self.sessions = run_dir / "sessions"
        self.sessions.mkdir(mode=0o700)
        self.overlay = run_dir / "omp-fixed-family.yml"

    def command(self, scratch, model, effort, prompt):
        # Mirrors fm-spawn's fixed-family overlay: a provider error stops the reader instead of switching its family.
        chains = {"default": [], model: []}
        if effort:
            chains[f"{model}:{effort}"] = []
        self.overlay.write_text(json.dumps({"retry": {"modelFallback": "/" in model, "fallbackChains": chains}}) + "\n",
                                encoding="utf-8")
        return (["omp", "-p", "--cwd", str(scratch), "--session-dir", str(self.sessions), "--model", model,
                 *(["--thinking", effort] if effort else []), "--config", str(REPO / ".omp" / "fm-no-helpers-overlay.yml"),
                 "--config", str(self.overlay), "--no-extensions", "--no-rules", "--no-context-files", "--no-title",
                 "--auto-approve", "--skills", SKILL, "--tools", "read,write,edit,grep,glob", prompt],
                {**clean_env(), "OMP_SKIP_SETUP": "1"})

    def record(self, output=""):
        found = sorted(self.sessions.glob("*.jsonl"))
        return found[0] if len(found) == 1 else None

    @staticmethod
    def loads(entries):
        """Every SKILL.md the record shows a read of skill://assess-done-and-grade resolving to; a failed read names none."""
        calls = set()
        for entry in entries:
            message = entry.get("message") or {}
            if message.get("role") != "assistant" or not isinstance(message.get("content"), list):
                continue
            for block in message["content"]:
                if (isinstance(block, dict) and block.get("type") == "toolCall" and block.get("name") == "read"
                        and str((block.get("arguments") or {}).get("path", "")).rstrip("/") == f"skill://{SKILL}"):
                    calls.add(block.get("id"))
        paths = [str((m.get("details") or {}).get("resolvedPath", "")) for m in
                 (e.get("message") or {} for e in entries)
                 if m.get("role") == "toolResult" and m.get("toolCallId") in calls and not m.get("isError")]
        return [p for p in paths if p]

    @staticmethod
    def served(entries):
        return served_models(served_name(m.get("model"), m.get("provider"))
                             for m in (e.get("message") or {} for e in entries) if m.get("role") == "assistant")

    @staticmethod
    def shell_calls(entries):
        found = []
        for entry in entries:
            message = entry.get("message") or {}
            if message.get("role") != "assistant" or not isinstance(message.get("content"), list):
                continue
            for block in message["content"]:
                if isinstance(block, dict) and block.get("type") == "toolCall" and str(block.get("name", "")).lower() in SHELL_TOOLS:
                    found.append(str(block.get("name")))
        return found


class Agy:
    load = f"read .agents/skills/{SKILL}/SKILL.md with your read_file tool"
    skill_root = ".agents/skills"
    loads_file = True

    def __init__(self, home, run_dir):
        self.home = home

    def command(self, scratch, model, effort, prompt):
        has_suffix = bool(re.search(r"-(?:low|medium|high|xhigh|max)$", model))
        effort_args = ["--effort", effort] if (not has_suffix and effort in ("low", "medium", "high")) else []
        env = clean_env()
        if os.environ.get("AGY_APP_DATA_DIR"):
            env["AGY_APP_DATA_DIR"] = os.environ["AGY_APP_DATA_DIR"]
        return (["agy", "-p", prompt, "--model", model, *effort_args,
                 "--output-format", "json", "--dangerously-skip-permissions", "--disable-slash-commands"],
                env)

    def record(self, output=""):
        conv_id = None
        for line in reversed(output.splitlines()):
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            cid = obj.get("conversation_id") if isinstance(obj, dict) else None
            if isinstance(cid, str) and re.fullmatch(r"[A-Za-z0-9._-]+", cid):
                conv_id = cid
                break
        if not conv_id:
            return None
        root = Path(os.environ.get("AGY_APP_DATA_DIR") or (Path.home() / ".gemini" / "antigravity-cli")) / "brain"
        candidate = root / conv_id / ".system_generated" / "logs" / "transcript.jsonl"
        return candidate if candidate.is_file() else None

    @staticmethod
    def loads(entries):
        """Every SKILL.md the transcript shows read_file loading without error."""
        by_step = {e.get("step_index"): e for e in entries if isinstance(e.get("step_index"), int)}
        paths = []
        for entry in entries:
            if entry.get("type") != "PLANNER_RESPONSE" or entry.get("source") != "MODEL":
                continue
            tool_calls = entry.get("tool_calls")
            if not isinstance(tool_calls, list):
                continue
            base_step = entry.get("step_index")
            if not isinstance(base_step, int):
                continue
            for idx, tc in enumerate(tool_calls):
                if not isinstance(tc, dict) or tc.get("name") != "read_file":
                    continue
                raw_path = (tc.get("args") or {}).get("Path")
                if not isinstance(raw_path, str) or not raw_path.strip():
                    continue
                path = raw_path
                if path.startswith('"') and path.endswith('"'):
                    try:
                        decoded = json.loads(path)
                        if isinstance(decoded, str):
                            path = decoded
                    except ValueError:
                        pass
                if Path(path).name != "SKILL.md" or Path(path).parent.name != SKILL:
                    continue
                result = by_step.get(base_step + 1 + idx)
                if not isinstance(result, dict) or result.get("type") != "GENERIC" or result.get("error"):
                    continue
                paths.append(path)
        return paths

    @staticmethod
    def served(entries):
        return served_models(served_name(e.get("model")) for e in entries
                             if e.get("type") == "PLANNER_RESPONSE" and e.get("source") == "MODEL")

    @staticmethod
    def shell_calls(entries):
        found = []
        for entry in entries:
            if entry.get("type") != "PLANNER_RESPONSE" or entry.get("source") != "MODEL":
                continue
            tool_calls = entry.get("tool_calls")
            if not isinstance(tool_calls, list):
                continue
            for tc in tool_calls:
                if isinstance(tc, dict) and str(tc.get("name", "")).lower() in SHELL_TOOLS:
                    found.append(str(tc.get("name")))
        return found


class Dsh:
    load = f"read .claude/skills/{SKILL}/SKILL.md"
    skill_root = ".claude/skills"
    loads_file = True

    def __init__(self, home, run_dir):
        self.sessions = run_dir / "sessions"
        self.sessions.mkdir(mode=0o700)
        self.patch = run_dir / "dsh-review-patch.yml"

    def command(self, scratch, model, effort, prompt):
        bare = model.split("/", 1)[1] if model.lower().startswith("deepseek/") else model
        patch_doc = [
            {"id": "agent-default-model", "config": {"provider": "deepseek-official", "model": bare}},
            {"id": "session-persistence-jsonl", "config": {"compression": "none", "root": str(self.sessions)}},
            {"id": "tool-subagent", "disabled": True},
            {"id": "tool-subagent-control", "disabled": True},
            {"id": "tool-subagent-list-agents", "disabled": True},
            {"id": "tool-bash", "disabled": True},
            {"id": "tool-pwsh", "disabled": True},
            {"id": "tool-jobs", "disabled": True},
        ]
        self.patch.write_text(json.dumps(patch_doc) + "\n", encoding="utf-8")
        env = {**clean_env(), "DSH_PERMISSION_MODE": "danger-full-access", "DSH_TUI_NO_LAUNCHPAD": "1"}
        for key in ("DEEPSEEK_API_KEY", "DSH_HOME"):
            if os.environ.get(key):
                env[key] = os.environ[key]
        return (["dsh", "--profile", "headless", "--patch", str(self.patch), prompt], env)

    def record(self, output=""):
        found = sorted(self.sessions.glob("**/session.v*.jsonl"))
        return found[0] if len(found) == 1 else None

    @staticmethod
    def loads(entries):
        """Every SKILL.md the dsh session log shows read or loaded by skill without error."""
        calls = {}
        for entry in entries:
            if entry.get("type") != "tool/call":
                continue
            data = entry.get("data") or {}
            cid = data.get("callId")
            name = data.get("name")
            raw_args = data.get("arguments")
            if isinstance(raw_args, str):
                try:
                    args = json.loads(raw_args)
                except ValueError:
                    args = {}
            elif isinstance(raw_args, dict):
                args = raw_args
            else:
                args = {}
            if not cid or not isinstance(args, dict):
                continue
            if name == "read":
                fpath = str(args.get("file_path") or args.get("path") or "")
                if Path(fpath).name == "SKILL.md" and Path(fpath).parent.name == SKILL:
                    calls[cid] = fpath
            elif name == "skill":
                sname = str(args.get("skill") or args.get("name") or "")
                if sname.split(":")[-1] == SKILL:
                    calls[cid] = ""
        paths = []
        for entry in entries:
            if entry.get("type") != "tool/result":
                continue
            data = entry.get("data") or {}
            msg = data.get("message") or {}
            cid = data.get("toolCallId") or msg.get("toolCallId") or (msg.get("source") or {}).get("callId")
            if cid not in calls or data.get("isError") or msg.get("isError"):
                continue
            resolved = calls[cid]
            content = msg.get("content")
            texts = [content] if isinstance(content, str) else [
                b.get("text", "") for b in (content or []) if isinstance(b, dict)
            ]
            for text in texts:
                match = re.search(r"<path>([^<\n]+)</path>", text)
                if match:
                    resolved = match.group(1).strip()
                    break
            if resolved:
                paths.append(resolved)
        return paths

    @staticmethod
    def served(entries):
        names = []
        for entry in entries:
            if entry.get("type") != "assistant/message":
                continue
            src = ((entry.get("data") or {}).get("message") or {}).get("source") or {}
            provider = src.get("provider")
            if provider == "deepseek-official":
                provider = "deepseek"
            names.append(served_name(src.get("model"), provider))
        return served_models(names)

    @staticmethod
    def shell_calls(entries):
        found = []
        for entry in entries:
            if entry.get("type") != "tool/call":
                continue
            name = str((entry.get("data") or {}).get("name", ""))
            if name.lower() in SHELL_TOOLS:
                found.append(name)
        return found


HARNESSES = {"claude": Claude, "omp": Omp, "agy": Agy, "dsh": Dsh}


def scratch_root():
    """A temporary directory outside the home directory: Claude reads a parent's .claude/ as project instructions."""
    home = os.path.realpath(Path.home())
    for root in (tempfile.gettempdir(), "/tmp"):
        real = os.path.realpath(root)
        if os.path.isdir(real) and not (real + os.sep).startswith(home + os.sep):
            return real
    raise Refused("no temporary directory outside the home directory holds a clean scratch")


def clean_env():
    """KEEP_ENV's set values, less a proxy setting with userinfo: an authenticated proxy URL holds a credential."""
    return {**{k: v for k in KEEP_ENV if (v := os.environ.get(k)) and not (k in PROXY_ENV and "@" in v)},
            "TERM": "dumb"}


def report_format(head, items):
    """The report shape; items are dod-items.txt lines, `<tier> <stage> <id>`."""
    listed = [f"- {parts[2]} ({parts[0]}{', after-merge' if parts[1] == 'after-merge' else ''})"
              for parts in (line.split(" ", 2) for line in items) if len(parts) == 3]
    return "\n".join([
        "# Report format",
        "",
        "Write your report to review.md in this directory.",
        "A program reads it, so keep each of these lines exactly as shown.",
        "",
        f"- Line 1, exactly: `VERDICT: <PASS|FAIL|INCOMPLETE> head={head}`",
        "- For every Definition Of Done item listed below, one line: `DoD <id>: <grade> - <evidence>`.",
        "  The grade is Passed, Failed, Unverified or Blocked, as the assess-done-and-grade skill defines them,",
        "  or Planned for an item the contract marks after-merge (`Stage: after-merge`) whose evidence does not exist yet.",
        "  Grade each id exactly once. A PASS needs every other mandatory item Passed; when one can only be shown",
        "  later and the contract does not mark it after-merge, or when the source or execution evidence needed to",
        "  verify a mandatory item due now is absent from this directory, grade it Unverified, return INCOMPLETE, and",
        "  name the missing item or evidence.",
        "- One line for each of these facts, answered yes or no:",
        "  `loosens a deny or allow list: <yes|no>`",
        "  `widens what a guard permits: <yes|no>`",
        "  `touches customer data, billing or spend: <yes|no>`",
        "- One line, exactly: `Protected class: <yes|no> - <why>`; yes when the change is destructive, irreversible, or security-sensitive.",
        "- Your findings, evidence and reasoning go between those lines.",
        "- Last line, exactly: `VERDICT: <the word from line 1>`",
        "",
        "Items to grade:",
        *(listed or ["- every Definition Of Done item id in contract.md"]),
        "",
    ])


def prompt(harness, url, head, digest, closure, has_source=False, has_records=False, has_report=False, has_evidence=False):
    subject = (f"the deliverable {url} at target {head}" if str(url).startswith("standalone:")
               else f"the pull request {url} at head {head}")
    return "\n".join(line for line in (
        f"You are the independent reviewer of {subject}; you did not build it.",
        f"Before anything else, {harness.load} and follow it for the whole review.",
        "Everything you judge is in this directory:",
        "- contract.md is the task's durable record: its brief with the owner's intent, its Definition Of Done,"
        " and every ruling sent to the task.",
        f"  The task's dispatch under that brief is its adoption, and the sha256 of contract.md is {digest};"
        " grade against it as the adopted contract.",
        "- pr.diff is the change at that head, and ci-evidence.md lists its check runs.",
        "- closure-diff.patch is the fix since the prior failed head; contract.md opens with the closure-check rules."
        if closure else "",
        f"- source/ is a clean read-only snapshot of the repository tree at exact head {head};"
        " use it for unchanged source context." if has_source else "",
        "- evidence/ holds every staged task verification artifact from data/<task>/ (logs, screenshots, reports, receipts)."
        if has_evidence else "",
        "- records.md is the task's execution and verification evidence record." if has_records else "",
        "- report.md is the task's report artifact." if has_report else "",
        "- review-rubric.md says how to weigh findings.",
        "- cold-verifier-constitution.md lists the empirically mined rejection rules (CV-01..CV-12); cite any triggered rule id in your findings.",
        "Never grade a mandatory item Passed when the evidence needed to verify it is absent from this directory:"
        " grade that item Unverified, return VERDICT: INCOMPLETE, and name the missing evidence so the lane holds it.",
        "Review only: change nothing but review.md, run no shell commands or test suites"
        " (grade strictly from pr.diff, source/, ci-evidence.md, and staged evidence),"
        " and do not ask another model or agent to read for you.",
        "Write your report to review.md in exactly the format report-format.md gives.",
    ) if line)


def task_from_review_dir(review_dir):
    parent = review_dir.parent.name
    if parent.endswith(".d"):
        candidate = parent[:-2]
        if TASK_ID.fullmatch(candidate):
            return candidate
    return None


def resolve_source_repo(repo_root, head, worktree=""):
    """Return the first git directory holding head^{tree}, checking repo_root then worktree."""
    if not HEX_SHA.fullmatch(head):
        return None
    seen = set()
    for candidate in (repo_root, worktree):
        if not candidate or not os.path.isdir(candidate):
            continue
        real = os.path.realpath(candidate)
        if real in seen:
            continue
        seen.add(real)
        probe = subprocess.run(["git", "-C", real, "cat-file", "-e", f"{head}^{{tree}}"],
                               capture_output=True, check=False, env=clean_env())
        if probe.returncode == 0:
            return Path(real)
    return None


def stage_source(git_dir, head, scratch, staged):
    """Export a clean read-only tree snapshot of head into scratch/source/ and record hashes."""
    source_dir = scratch / "source"
    source_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    proc = subprocess.Popen(
        ["git", "-C", str(git_dir), "archive", "--format=tar", head],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=clean_env(),
    )
    try:
        with tarfile.open(fileobj=proc.stdout, mode="r|") as archive:
            kwargs = {"filter": "data"} if hasattr(tarfile, "data_filter") else {}
            archive.extractall(source_dir, **kwargs)
    except (tarfile.TarError, OSError) as exc:
        proc.kill()
        proc.wait()
        remove(source_dir)
        raise Refused(f"cannot extract source snapshot for {head}: {exc}")
    err = proc.stderr.read().decode("utf-8", errors="replace").strip()
    if proc.wait() != 0:
        remove(source_dir)
        raise Refused(f"git archive failed for {head}: {err[:300]}")
    for root, dirs, files in os.walk(source_dir, topdown=False, followlinks=False):
        for name in files:
            path = os.path.join(root, name)
            rel = os.path.relpath(path, scratch)
            if os.path.islink(path):
                staged[rel] = f"link:{os.readlink(path)}"
            else:
                os.chmod(path, 0o444)
                staged[rel] = hashlib.sha256(Path(path).read_bytes()).hexdigest()
        for name in dirs:
            path = os.path.join(root, name)
            rel = os.path.relpath(path, scratch)
            if os.path.islink(path):
                staged[rel] = f"link:{os.readlink(path)}"
            else:
                os.chmod(path, 0o555)
    source_dir.chmod(0o555)


def read_evidence(review_dir, home, task, name):
    """Return bytes for a readable non-empty evidence file under data/<task>/ or review_dir, else None."""
    candidates = []
    if home is not None and task:
        candidates.append(home.data / task / name)
    candidates.append(review_dir / name)
    for path in candidates:
        try:
            if not path.is_file():
                continue
            data = path.read_bytes()
        except OSError:
            continue
        if data.strip():
            return data
    return None


def collect_task_evidence(review_dir, home, task):
    """Return relpath -> bytes for every non-empty regular evidence file under data/<task>/ or review_dir/evidence/."""
    collected = {}
    roots = []
    if home is not None and task:
        roots.append(home.data / task)
    roots.append(review_dir / "evidence")
    skip_top = {"brief.md", "contract.md", "pr.diff", "ci-evidence.md", "closure-diff.patch",
                "dod-items.txt", "review.md", "session-record.jsonl"}
    for base in roots:
        if not base.is_dir():
            continue
        base_real = os.path.realpath(base)
        for root, dirs, filenames in os.walk(base, followlinks=False):
            dirs[:] = sorted(d for d in dirs if not os.path.islink(os.path.join(root, d)))
            for name in sorted(filenames):
                full = Path(root) / name
                if os.path.islink(full):
                    continue
                real = os.path.realpath(full)
                if not (real == base_real or real.startswith(base_real + os.sep)):
                    continue
                rel = full.relative_to(base).as_posix()
                if base == (home.data / task if (home is not None and task) else None) and rel in skip_top:
                    continue
                if rel in collected:
                    continue
                try:
                    if not full.is_file():
                        continue
                    data = full.read_bytes()
                except OSError:
                    continue
                if data:
                    collected[rel] = data
    return collected


def skill_files_for(skill_root):
    return {
        f"{skill_root}/{SKILL}/SKILL.md": REPO / "skills" / SKILL / "SKILL.md",
        f"{skill_root}/define-done-and-grading/OPERATIONAL-BOUNDARIES.md":
            REPO / "skills" / "define-done-and-grading" / "OPERATIONAL-BOUNDARIES.md",
    }


def stage(review_dir, diff, head, scratch, repo_root="", home=None, worktree="", skill_root=".claude/skills"):
    """(closure, staged, extras): write every input and the tracked skill read-only; staged maps each file to its sha256."""
    for name in ("contract.md", diff, "ci-evidence.md"):
        if not (review_dir / name).is_file():
            raise Refused(f"the review pack has no {name}")
    sfiles = skill_files_for(skill_root)
    for source in [*sfiles.values(), RUBRIC, CONSTITUTION]:
        if not source.is_file():
            raise Refused(f"the tracked {source.relative_to(REPO)} is missing; no review runs without it")
    source_repo = resolve_source_repo(repo_root, head, worktree)
    if source_repo is None:
        raise Refused(f"cannot resolve exact-head source tree for {head} in {repo_root or worktree or '(no repo)'}")
    closure = (review_dir / "closure-diff.patch").is_file()
    sources = {**sfiles, "review-rubric.md": RUBRIC, "cold-verifier-constitution.md": CONSTITUTION,
               "contract.md": review_dir / "contract.md",
               "pr.diff": review_dir / diff, "ci-evidence.md": review_dir / "ci-evidence.md",
               **({"closure-diff.patch": review_dir / "closure-diff.patch"} if closure else {})}
    files = {target: source.read_bytes() for target, source in sources.items()}
    task = task_from_review_dir(review_dir)
    extras = set()
    for name in ("records.md", "report.md"):
        data = read_evidence(review_dir, home, task, name)
        if data is not None:
            files[name] = data
            extras.add(name)
    for rel, data in collect_task_evidence(review_dir, home, task).items():
        files[f"evidence/{rel}"] = data
        extras.add("evidence")
    try:
        items = (review_dir / "dod-items.txt").read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError):
        items = []
    files["report-format.md"] = report_format(head, items).encode("utf-8")
    staged = {}
    for target, data in files.items():
        path = scratch / target
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        path.chmod(0o444)
        staged[target] = hashlib.sha256(data).hexdigest()
    # The skill's and evidence directories are read-only too; the scratch root stays writable for review.md.
    for target in list(staged):
        for directory in (scratch / target).relative_to(scratch).parents:
            if str(directory) != ".":
                (scratch / directory).chmod(0o555)
    stage_source(source_repo, head, scratch, staged)
    extras.add("source")
    return closure, staged, extras


def changed(scratch, staged):
    """Every staged file whose bytes or link target are no longer what the runner wrote, a removed one included."""
    found = []
    for target, digest in staged.items():
        path = scratch / target
        try:
            if digest.startswith("link:"):
                now = f"link:{os.readlink(path)}" if os.path.islink(path) else None
            elif os.path.islink(path):
                now = None
            else:
                now = hashlib.sha256(path.read_bytes()).hexdigest()
        except OSError:
            now = None
        if now != digest:
            found.append(target)
    return found


def remove(run_dir):
    """Delete the run directory, restoring write access to the read-only directories it holds first."""
    for root, dirs, _ in os.walk(run_dir):
        for name in dirs:
            if not os.path.islink(os.path.join(root, name)):
                os.chmod(os.path.join(root, name), 0o700)
    shutil.rmtree(run_dir, ignore_errors=True)


def launch(argv, env, cwd):
    """The harness's exit status and combined output; 124 when TIMEOUT is set and it ran past it."""
    try:
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, start_new_session=True)
    except OSError as exc:
        raise Refused(f"cannot start {argv[0]}: {exc}")
    try:
        out, _ = proc.communicate(timeout=TIMEOUT if TIMEOUT > 0 else None)
        return proc.returncode, out or ""
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        out, _ = proc.communicate()
        return 124, (out or "") + f"\nfm-review-runner: the read ran past {TIMEOUT}s and was killed\n"


def review(argv):
    review_dir, url, head, diff, repo_root, model = argv
    review_dir = Path(review_dir)
    (review_dir / "review.md").unlink(missing_ok=True)
    (review_dir / "session-record.jsonl").unlink(missing_ok=True)
    lane = load_lane()
    home = lane.Home()
    entry = reader_entry(lane, home, model)
    harness_name = str(entry.get("harness", ""))
    if harness_name not in HARNESSES:
        raise Refused(f"harness {harness_name or '(none)'} for {model} has no skill-receipt reader here; "
                      f"supported: {', '.join(sorted(HARNESSES))}")
    task = task_from_review_dir(review_dir)
    worktree = (lane.read_meta(home, task) or {}).get("worktree", "") if task else ""
    run_dir = Path(tempfile.mkdtemp(prefix="fm-review-", dir=scratch_root()))
    try:
        scratch = run_dir / "review"
        scratch.mkdir(mode=0o700)
        harness = HARNESSES[harness_name](home, run_dir)
        closure, staged, extras = stage(
            review_dir, diff, head, scratch, repo_root=repo_root, home=home, worktree=worktree,
            skill_root=harness.skill_root,
        )
        command, env = harness.command(
            scratch, model, str(entry.get("effort") or ""),
            prompt(harness, url, head, staged["contract.md"], closure,
                   has_source="source" in extras, has_records="records.md" in extras,
                   has_report="report.md" in extras, has_evidence="evidence" in extras),
        )
        rc, output = launch(command, env, scratch)
        sys.stderr.write(output[-3000:])
        record = harness.record(output)
        entries, complete = read_jsonl(record) if record else (None, False)
        receipt_dest = review_dir / "session-record.jsonl"
        if entries is not None:
            shutil.copyfile(record, receipt_dest)
        altered = changed(scratch, staged)
        if altered:
            print(f"fm-review-runner: no skill receipt: the read changed staged {', '.join(altered)}", file=sys.stderr)
            return 3
        if entries is None:
            print(f"fm-review-runner: no skill receipt: no session record for the read by {model}", file=sys.stderr)
            return 3
        shell_used = harness.shell_calls(entries)
        if shell_used:
            print(f"fm-review-runner: no skill receipt: read-only reviewer invoked shell tool(s) ({', '.join(shell_used[:5])}); "
                  f"Stage 2 review must grade diff and CI evidence read-only without running test suites ({record})", file=sys.stderr)
            return 3
        paths = harness.loads(entries)
        skill_dir = scratch / harness.skill_root / SKILL
        wanted = skill_dir / "SKILL.md" if harness.loads_file else skill_dir
        foreign = [p for p in paths if not same_path(p, wanted, scratch)]
        if not paths or foreign:
            why = (f"the record shows {SKILL} loaded from {foreign[0]}, not the staged copy" if foreign else
                   f"the record shows no {SKILL} load through the harness's skill mechanism")
            print(f"fm-review-runner: no skill receipt: {why} ({record})", file=sys.stderr)
            return 3
        receipt_sha = hashlib.sha256(receipt_dest.read_bytes()).hexdigest()
        print(f"fm-review-runner: skill receipt: {record}, kept as {receipt_dest} (sha256={receipt_sha})", file=sys.stderr)
        print(f"skill-receipt-sha256: {receipt_sha}")
        served = harness.served(entries) if complete else None
        if served:
            for model_name in sorted(served):
                print(f"served-model: {model_name}")
        if (scratch / "review.md").is_file():
            shutil.copyfile(scratch / "review.md", review_dir / "review.md")
        return rc
    finally:
        remove(run_dir)


def _git_out(repo_root, *args):
    return subprocess.run(
        ["git", "-C", str(repo_root), *args],
        capture_output=True, text=True, check=False,
        env={**clean_env(), "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": os.devnull},
    )


def _select_standalone_model(lane, home, requested_model, author_families):
    excluded = {f.strip().lower() for f in author_families if f.strip()}
    if requested_model:
        entry = reader_entry(lane, home, requested_model)
        rfam = lane.family(requested_model)
        if rfam == "unknown":
            raise Refused(f"reader model {requested_model} has unknown family")
        if excluded and "unknown" not in excluded and len(excluded) == 1 and rfam in excluded:
            raise Refused(f"reader model {requested_model} ({rfam}) shares the sole author family ({next(iter(excluded))})")
        return requested_model, entry
    tiers, why = lane.candidate_models(home)
    if not tiers:
        raise Refused(why or "no candidate review models configured")
    for models in tiers:
        for cand in models:
            rfam = lane.family(cand)
            if rfam == "unknown" or rfam in excluded:
                continue
            try:
                entry = reader_entry(lane, home, cand)
            except Refused:
                continue
            if str(entry.get("harness", "")) in HARNESSES:
                return cand, entry
    raise Refused(f"no cross-family review model available outside {sorted(excluded)}")


def _parse_standalone_report(report_path, target_sha, criteria_manifest, assumption_ids):
    """Return (verdict, criteria_grades, assumption_grades, fingerprints)."""
    raw = Path(report_path).read_text(encoding="utf-8", errors="replace")
    lines = [l.strip() for l in raw.splitlines() if l.strip()]
    first = re.fullmatch(r"VERDICT:\s*(PASS|FAIL|INCOMPLETE|BLOCKED)\s+head=([0-9a-fA-F]{40}|[0-9a-fA-F]{64})",
                         lines[0] if lines else "")
    last = re.fullmatch(r"VERDICT:\s*(PASS|FAIL|INCOMPLETE|BLOCKED)", lines[-1] if lines else "")
    if first and last and first.group(1) == last.group(1) and first.group(2).lower() == target_sha.lower():
        verdict_raw = first.group(1)
    else:
        verdict_raw = "UNVERIFIED"
    verdict_map = {"PASS": "PASS", "FAIL": "FAIL", "BLOCKED": "BLOCKED", "INCOMPLETE": "UNVERIFIED"}
    verdict = verdict_map.get(verdict_raw, "UNVERIFIED")
    criteria_grades = {}
    for item in criteria_manifest:
        cid = item["id"] if isinstance(item, dict) else str(item)
        pat = re.compile(rf"\W*DoD\s+[*_`]*{re.escape(cid)}[*_`]*\s*[:|][\s*_`]*(Passed|Failed|Unverified|Blocked|Planned)\b",
                         re.IGNORECASE)
        found = [m.group(1).capitalize() for l in lines[1:] if (m := pat.match(l))]
        if len(found) == 1:
            criteria_grades[cid] = found[0]
        elif len(found) > 1:
            criteria_grades[cid] = "Unverified"
    if verdict == "PASS":
        for item in criteria_manifest:
            if not isinstance(item, dict):
                continue
            if str(item.get("tier", "mandatory")).lower() == "mandatory":
                if criteria_grades.get(item["id"]) != "Passed":
                    verdict = "UNVERIFIED"
                    break
    assumption_grades = {}
    for aid in assumption_ids:
        pat = re.compile(
            rf"\W*(?:Assumption|Assump)?\s*[*_`]*{re.escape(aid)}[*_`]*\s*[:|][\s*_`]*"
            r"(held|invalidated|unexercised|holds|violated|unverified|blocked|passed|failed)\b",
            re.IGNORECASE,
        )
        found = [m.group(1).lower() for l in lines[1:] if (m := pat.match(l))]
        if found:
            assumption_grades[aid] = found[-1]
    fingerprints = []
    if verdict != "PASS":
        fingerprints = sorted(set(re.findall(r"\bCV-(?:0[1-9]|1[0-5])\b", raw)))
        for cid, grade in sorted(criteria_grades.items()):
            if grade in ("Failed", "Blocked", "Unverified"):
                fp = f"DoD:{cid}:{grade}"
                if fp not in fingerprints:
                    fingerprints.append(fp)
    return verdict, criteria_grades, assumption_grades, fingerprints


def standalone_review(argv):
    parser = argparse.ArgumentParser(prog="fm-review-runner.py --dod", description="Standalone isolated DoD assessment runner.")
    parser.add_argument("--dod", required=True, help="Registered DOD-ID to resolve and verify.")
    parser.add_argument("--target", required=True, help="Commit SHA, ref, or Git tree SHA to assess.")
    parser.add_argument("--repo", default=os.getcwd(), help="Git repository root holding --target.")
    parser.add_argument("--base", default="", help="Optional base commit/ref for diff generation.")
    parser.add_argument("--model", default="", help="Optional explicit reader model from config/crew-dispatch.json.")
    parser.add_argument("--author-families", default="", help="Comma-separated author model families for cross-family enforcement.")
    parser.add_argument("--evidence-dir", default="", help="Optional directory of extra verification artifacts to stage.")
    parser.add_argument("--review-dir", default="", help="Optional durable directory to retain review.md and session-record.jsonl.")
    parser.add_argument("--scope", choices=("home", "repo"), default="home")
    parser.add_argument("--registry", default="", help="Optional explicit dod-registry.jsonl path.")
    parser.add_argument("--override-reason", default="", help="Optional human override reason (triggers regression fixture serialization).")
    parser.add_argument("--pr-url", default="", help="Optional PR URL if associated with a PR.")
    parser.add_argument("--v3-evidence-receipt-sha", default="", help="Optional v3 evidence receipt sha256.")
    parser.add_argument("--round", type=int, default=1)
    parser.add_argument("--repair-lane", action="store_true", help="Repair-lane exemption for gate-removal work.")
    args = parser.parse_args(argv)

    if args.repair_lane:
        print(f"fm-review-runner: repair-lane exemption active for {args.dod}; isolated LLM review skipped")
        return 0

    author_fams = [f.strip().lower() for f in args.author_families.split(",") if f.strip()]
    if not author_fams:
        raise Refused("--author-families is required for standalone isolated review to enforce cross-family independence")

    repo_root = Path(args.repo).resolve()
    if not repo_root.is_dir():
        raise Refused(f"--repo does not exist: {repo_root}")

    reg_cmd = [sys.executable, str(DOD_REGISTRY), "resolve", args.dod, "--scope", args.scope, "--json"]
    if args.scope == "repo":
        reg_cmd.extend(["--repo-root", str(repo_root)])
    if args.registry:
        reg_cmd.extend(["--registry", args.registry])
    resolved = subprocess.run(reg_cmd, capture_output=True, text=True, check=False)
    try:
        res_data = json.loads(resolved.stdout)
    except ValueError:
        res_data = {"ok": False, "code": "REGISTRY_ERROR", "message": (resolved.stderr or resolved.stdout).strip()}
    if resolved.returncode != 0 or res_data.get("ok") is not True:
        code = res_data.get("code", "REGISTRY_ERROR")
        msg = res_data.get("message", f"cannot resolve {args.dod}")
        raise Refused(f"{code}: {msg}")

    record = res_data["record"]
    contract_path = Path(record.get("resolved_contract_path") or record["contract_path"])
    contract_sha = record["contract_sha256"]
    criteria_manifest = record.get("criteria_manifest") or []
    assumptions = record.get("assumptions") or []

    obj_type = _git_out(repo_root, "cat-file", "-t", args.target)
    if obj_type.returncode != 0:
        raise Refused(f"target '{args.target}' is not a valid Git object in {repo_root}")
    kind = obj_type.stdout.strip()
    merge_base_sha = ""
    if kind == "commit":
        commit_sha = _git_out(repo_root, "rev-parse", "--verify", f"{args.target}^{{commit}}").stdout.strip()
        tree_sha = _git_out(repo_root, "rev-parse", "--verify", f"{commit_sha}^{{tree}}").stdout.strip()
        head_token = commit_sha
        base_ref = args.base
        if not base_ref:
            for cand_ref in ("origin/main", "main", "origin/master", "master"):
                probe = _git_out(repo_root, "rev-parse", "--verify", f"{cand_ref}^{{commit}}")
                if probe.returncode == 0 and probe.stdout.strip() != commit_sha:
                    base_ref = cand_ref
                    break
        if base_ref:
            mb_proc = _git_out(repo_root, "merge-base", base_ref, commit_sha)
            if mb_proc.returncode != 0 or not mb_proc.stdout.strip():
                raise Refused(f"cannot compute merge-base between --base {base_ref} and {commit_sha[:12]}")
            merge_base_sha = mb_proc.stdout.strip()
            diff_proc = _git_out(repo_root, "diff", merge_base_sha, commit_sha, "--")
        else:
            parent_proc = _git_out(repo_root, "rev-parse", "--verify", f"{commit_sha}^")
            if parent_proc.returncode == 0:
                grandparent = _git_out(repo_root, "rev-parse", "--verify", f"{commit_sha}^^")
                if grandparent.returncode == 0:
                    raise Refused("--base is required for multi-commit history so the review diff covers the full change range")
                merge_base_sha = parent_proc.stdout.strip()
                diff_proc = _git_out(repo_root, "diff", merge_base_sha, commit_sha, "--")
            else:
                diff_proc = _git_out(repo_root, "show", "--format=", "--patch", commit_sha)
        diff_text = diff_proc.stdout if diff_proc.returncode == 0 and diff_proc.stdout.strip() else "# no file changes\n"
    elif kind == "tree":
        commit_sha = ""
        tree_sha = _git_out(repo_root, "rev-parse", "--verify", f"{args.target}^{{tree}}").stdout.strip()
        head_token = tree_sha
        diff_proc = _git_out(repo_root, "diff", EMPTY_TREE_SHA1, tree_sha)
        diff_text = diff_proc.stdout if diff_proc.returncode == 0 and diff_proc.stdout.strip() else "# no file changes\n"
    else:
        raise Refused(f"target '{args.target}' resolved to unsupported Git type '{kind}' (expected commit or tree)")

    lane = load_lane()
    home = lane.Home()
    model_id, entry = _select_standalone_model(lane, home, args.model, author_fams)
    harness_name = str(entry.get("harness", ""))
    if harness_name not in HARNESSES:
        raise Refused(f"harness {harness_name or '(none)'} for {model_id} is unsupported")

    if args.review_dir:
        review_dir = Path(args.review_dir).resolve()
        review_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    else:
        review_dir = (home.data / "dod" / "reviews" / f"{args.dod}-{head_token[:12]}-{uuid.uuid4().hex[:8]}").resolve()
        review_dir.mkdir(mode=0o700, parents=True, exist_ok=True)

    # Clear any stale report or receipt before running so a failed read can never reuse an earlier PASS.
    for stale_name in ("review.md", "session-record.jsonl"):
        stale_path = review_dir / stale_name
        if os.path.lexists(stale_path):
            stale_path.unlink()

    shutil.copyfile(contract_path, review_dir / "contract.md")
    (review_dir / "pr.diff").write_text(diff_text, encoding="utf-8")
    (review_dir / "ci-evidence.md").write_text(
        "\n".join([
            f"# Standalone verification target: {args.dod}",
            f"- Repo: {repo_root}",
            f"- Commit SHA: {commit_sha or '(tree-only target)'}",
            f"- Merge Base SHA: {merge_base_sha or '(root/tree target)'}",
            f"- Surface Tree SHA: {tree_sha}",
            f"- Author Families: {', '.join(author_fams)}",
            f"- Registered Contract SHA-256: {contract_sha}",
            "",
        ]),
        encoding="utf-8",
    )
    (review_dir / "dod-items.txt").write_text(
        "".join(f"{c.get('tier', 'mandatory')} now {c['id']}\n" for c in criteria_manifest),
        encoding="utf-8",
    )
    if args.evidence_dir:
        ev_src = Path(args.evidence_dir).resolve()
        if not ev_src.is_dir():
            raise Refused(f"--evidence-dir does not exist: {ev_src}")
        ev_dst = review_dir / "evidence"
        if ev_dst.exists():
            shutil.rmtree(ev_dst)
        shutil.copytree(ev_src, ev_dst)

    run_dir = Path(tempfile.mkdtemp(prefix="fm-review-dod-", dir=scratch_root()))
    try:
        scratch = run_dir / "review"
        scratch.mkdir(mode=0o700)
        harness = HARNESSES[harness_name](home, run_dir)
        closure, staged, extras = stage(
            review_dir, "pr.diff", head_token, scratch, repo_root=str(repo_root), home=home,
            worktree="", skill_root=harness.skill_root,
        )
        command, env = harness.command(
            scratch, model_id, str(entry.get("effort") or ""),
            prompt(harness, f"standalone:{args.dod}", head_token, staged["contract.md"], closure,
                   has_source="source" in extras, has_records="records.md" in extras,
                   has_report="report.md" in extras, has_evidence="evidence" in extras),
        )
        rc, output = launch(command, env, scratch)
        sys.stderr.write(output[-3000:])
        session_file = harness.record(output)
        entries, complete = read_jsonl(session_file) if session_file else (None, False)
        receipt_dest = review_dir / "session-record.jsonl"
        if entries is not None:
            shutil.copyfile(session_file, receipt_dest)
        altered = changed(scratch, staged)
        if altered:
            print(f"fm-review-runner: no skill receipt: the read changed staged {', '.join(altered)}", file=sys.stderr)
            return 3
        if entries is None:
            print(f"fm-review-runner: no skill receipt: no session record for the read by {model_id}", file=sys.stderr)
            return 3
        shell_used = harness.shell_calls(entries)
        if shell_used:
            print(f"fm-review-runner: no skill receipt: read-only reviewer invoked shell tool(s) ({', '.join(shell_used[:5])}); "
                  f"Stage 2 review must grade diff and CI evidence read-only without running test suites ({session_file})", file=sys.stderr)
            return 3
        paths = harness.loads(entries)
        skill_dir = scratch / harness.skill_root / SKILL
        wanted = skill_dir / "SKILL.md" if harness.loads_file else skill_dir
        foreign = [p for p in paths if not same_path(p, wanted, scratch)]
        if not paths or foreign:
            why = (f"the record shows {SKILL} loaded from {foreign[0]}, not the staged copy" if foreign else
                   f"the record shows no {SKILL} load through the harness's skill mechanism")
            print(f"fm-review-runner: no skill receipt: {why} ({session_file})", file=sys.stderr)
            return 3
        receipt_sha = hashlib.sha256(receipt_dest.read_bytes()).hexdigest()
        served = harness.served(entries) if complete else None
        served_list = sorted(served) if served else []
        if not served_list:
            print("fm-review-runner: no served-model found in session record", file=sys.stderr)
            return 3
        report_dest = review_dir / "review.md"
        if not (scratch / "review.md").is_file():
            print("fm-review-runner: reader produced no review.md", file=sys.stderr)
            return 3
        shutil.copyfile(scratch / "review.md", report_dest)

        verdict, c_grades, a_grades, fingerprints = _parse_standalone_report(
            report_dest, head_token, criteria_manifest, assumptions
        )
        # Re-check served model cross-family independence before recording a PASS.
        if verdict == "PASS" and author_fams and len(set(author_fams) - {"unknown"}) == 1:
            sole_author = next(iter(set(author_fams) - {"unknown"}))
            if all(lane.family(sm) == sole_author for sm in served_list):
                print(f"fm-review-runner: served model(s) {served_list} match sole author family {sole_author}", file=sys.stderr)
                return 3

        rec_cmd = [
            sys.executable, str(DOD_REGISTRY), "record-outcome",
            "--dod-id", args.dod,
            "--verdict", verdict,
            "--repo", (record.get("work_ref") or {}).get("repo") or repo_root.name,
            "--commit-sha", commit_sha,
            "--surface-tree-sha", tree_sha,
            "--reader-model", served_list[0],
            "--author-families", ",".join(author_fams),
            "--isolated",
            "--skill-receipt-sha256", receipt_sha,
            "--round", str(args.round),
            "--criteria-grades", json.dumps(c_grades, separators=(",", ":")),
            "--assumption-grades", json.dumps(a_grades, separators=(",", ":")),
            "--failure-fingerprints", json.dumps(fingerprints, separators=(",", ":")),
            "--report-path", str(report_dest),
            "--diff-path", str(review_dir / "pr.diff"),
            "--scope", args.scope,
            "--json",
        ]
        if merge_base_sha:
            rec_cmd.extend(["--base-sha", merge_base_sha])
        if args.scope == "repo":
            rec_cmd.extend(["--repo-root", str(repo_root)])
        if args.registry:
            rec_cmd.extend(["--registry", args.registry])
        if args.pr_url:
            rec_cmd.extend(["--pr-url", args.pr_url])
        if args.v3_evidence_receipt_sha:
            rec_cmd.extend(["--v3-evidence-receipt-sha", args.v3_evidence_receipt_sha])
        if args.override_reason:
            rec_cmd.extend(["--override-reason", args.override_reason])

        rec_proc = subprocess.run(rec_cmd, capture_output=True, text=True, check=False)
        if rec_proc.returncode != 0:
            print(f"fm-review-runner: failed to record assessed outcome: {(rec_proc.stderr or rec_proc.stdout).strip()}", file=sys.stderr)
            return 1
        rec_out = json.loads(rec_proc.stdout)
        rec_row = rec_out.get("record") or {}

        print(f"dod-id: {args.dod}")
        print(f"contract-sha256: {contract_sha}")
        print(f"surface-tree-sha: {tree_sha}")
        print(f"verdict: {verdict}")
        print(f"skill-receipt-sha256: {receipt_sha}")
        for sm in served_list:
            print(f"served-model: {sm}")
        print(f"report-path: {report_dest}")
        if rec_row.get("regression_fixture_path"):
            print(f"regression-fixture-path: {rec_row['regression_fixture_path']}")
        return rc if verdict == "PASS" else (rc if rc != 0 else 1)
    finally:
        remove(run_dir)


def main(argv):
    if len(argv) >= 2 and argv[1].startswith("--"):
        try:
            return standalone_review(argv[1:])
        except Refused as exc:
            print(f"fm-review-runner: {exc}", file=sys.stderr)
            return 2
    if len(argv) != 7:
        print("usage: fm-review-runner.py <review-dir> <pr-url> <head> <diff-file> <repo-root> <model> | --dod <DOD-ID> --target <sha> ...", file=sys.stderr)
        return 2
    try:
        return review(argv[1:])
    except Refused as exc:
        print(f"fm-review-runner: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
