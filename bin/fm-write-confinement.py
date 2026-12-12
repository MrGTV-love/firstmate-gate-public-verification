#!/usr/bin/env python3
"""Build a macOS Seatbelt profile for one isolated ship/scout worker.

Usage: fm-write-confinement.py --worktree DIR --home DIR --config DIR
       --projects DIR --data DIR --state DIR --task ID
       --harness {omp,claude} --profile FILE
       [--role {ship,spec,builder}]
       [--agent-dir DIR] [--branch NAME] [--protect DIR ...]
       [--claude-session UUID]
       fm-write-confinement.py --check-active STATE TASK

--check-active exits 0 only on Darwin when the calling process tree is
sandboxed and the kernel denies writes to the existing regular STATE/TASK.meta.
It inspects policy without attempting a write; missing proof exits 1.

Writes are allowed by default; the profile denies writes to named protected
assets: project primary checkouts, other task worktrees, nested
<worktree>/.claude/worktrees directories inside the task's own worktree, other tasks' state
records, every task's metadata and relaunch records, the home data root apart
from this task's directory and the duration ledger, other tasks' branches, loose
or packed (this task keeps its declared branch and its
archive/<task>-{submitted,pipeline}-<hex8> recovery branches), temp roots, Main-owned
records of this task, the shared legacy Jev audit, the review ledger and its
carry-over proof scratch directories, this home's config and .env,
harness config homes apart from
the running harness's measured runtime state, other Firstmate homes (--protect)
and other projects' no-mistakes gate repositories. Each protected folder and
every folder above it also refuses rename and deletion. --data is this task's
directory below the home data root. The build refuses while a protected ref
path in this repository's shared Git directory (packed-refs, HEAD, index,
commondir, other tasks' branch refs and reflogs, replace refs, other
worktrees' HEAD, index and commondir) or the home's review ledger
state/review-records.jsonl has a second hard link or is a symbolic link, or a
folder above a protected ref path is a symbolic link, naming the path and the link
count or target, because a write through such an alias would be judged by the
alias's path. A HEAD symbolic link to a refs/heads name stays allowed. Other
projects' and gate repositories' Git directories are not scanned. Task ids
come from the state/<id>.meta
records of this home and every --protect home. The caller wraps its final
launch with sandbox-exec -f FILE. Linux launch selection belongs to
fm-spawn.sh and deliberately does not invoke this builder. No credentials are
copied. Both profiles also deny reads of the named standard user/system shell
startup files, including canonical symlink targets, so child login/interactive
shells cannot reload operator secret exports through those named paths.
Neither profile denies reads of dotenv files, alternate credential loaders,
renamed copies or hard-link aliases of secret files.
"""
import argparse
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys

TASK_ID = r"[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}"
# Harness config homes below HOME. The running harness regains only its
# measured runtime state below; every other harness home stays protected.
HARNESS_HOMES = (".claude", ".claude.json", ".omp", ".codex", ".dsh", ".pi", ".grok", ".kimi", ".kimi-code",
                 ".cursor", ".gemini", ".rovo", ".rovodev", ".config/opencode", ".local/share/opencode")
# The only state/<task>.* records the worker tree itself writes; every other
# record of this task is Main-authored and stays protected.
WORKER_RECORDS = (
    r"(status|turn-ended|busy-state|live-model|jev-guard\.jsonl|omp-session\.json|claude-diagnostics\.jsonl)",
    r"inbox(/.*)?",
    r"busy-state\.lock(/.*)?",
    r"busy-state\.tmp\.[0-9]+",
    r"live-model\.[0-9]+\.tmp",
    r"omp-session\.json\.[0-9]+\.[0-9]+\.tmp",
)


def canonical(value):
    return str(Path(value).expanduser().resolve())


def quoted(value):
    return json.dumps(str(value), ensure_ascii=False)


def regex(pattern):
    # Seatbelt #"..." regex literals preserve backslashes, unlike ordinary
    # quoted Scheme strings. JSON's doubled backslashes would match the wrong
    # path and silently disable legitimate status/busy writes.
    return "(regex #" + quoted(pattern).replace("\\\\", "\\") + ")"


def under(root, pattern):
    return regex("^" + re.escape(root) + "/" + pattern + "$")


def ci_subpath_regex(root, rel):
    parts = ["".join(f"[{c.lower()}{c.upper()}]" if c.isalpha() else re.escape(c) for c in seg)
             for seg in rel.split("/")]
    return under(root, "/".join(parts) + r"(/.*)?")


def check_role_path_no_alias(worktree, rel, role, skip_subtrees=()):
    current = Path(worktree)
    for segment in rel.split("/"):
        current = current / segment
        if current.is_symlink():
            raise ValueError(f"role {role} protected path {current} is a symlink -> {os.readlink(current)}")
    try:
        st = current.lstat()
    except FileNotFoundError:
        return
    if stat.S_ISREG(st.st_mode) and st.st_nlink > 1:
        raise ValueError(f"role {role} protected path {current} has hard link count {st.st_nlink}")
    if stat.S_ISDIR(st.st_mode):
        skip_abs = {str(Path(worktree) / s) for s in skip_subtrees}
        def _raise_walk_error(err):
            raise ValueError(f"role {role} protected subtree {current} cannot be scanned: {err}") from err
        for dirpath, dirnames, filenames in os.walk(current, followlinks=False, onerror=_raise_walk_error):
            kept_dirs = []
            for dname in dirnames:
                dpath = os.path.join(dirpath, dname)
                if dpath in skip_abs:
                    continue
                if os.path.islink(dpath):
                    raise ValueError(f"role {role} protected subtree {current} contains symlink {dpath} -> {os.readlink(dpath)}")
                kept_dirs.append(dname)
            dirnames[:] = kept_dirs
            for fname in filenames:
                fpath = os.path.join(dirpath, fname)
                fst = os.lstat(fpath)
                if stat.S_ISLNK(fst.st_mode):
                    raise ValueError(f"role {role} protected subtree {current} contains symlink {fpath} -> {os.readlink(fpath)}")
                if stat.S_ISREG(fst.st_mode) and fst.st_nlink > 1:
                    raise ValueError(f"role {role} protected file {fpath} has hard link count {fst.st_nlink}")


def role_confinement_rules(worktree, role):
    if role == "ship":
        return [], []
    if role == "builder":
        protected = ("tests", "vernant_engine/tests", "specs", ".github", "scripts/ci")
        allowed = ()
    elif role == "spec":
        protected = ("src", "vernant_engine", ".github", "scripts/ci")
        allowed = ("vernant_engine/tests",)
    else:
        raise ValueError(f"unknown worker role: {role}")
    rules = []
    anchors = []
    for rel in protected:
        check_role_path_no_alias(worktree, rel, role, skip_subtrees=allowed)
    for rel in allowed:
        check_role_path_no_alias(worktree, rel, role)
    for rel in protected:
        target = worktree + "/" + rel
        rules.append(f"(deny file-write* (subpath {quoted(target)}))")
        rules.append("(deny file-write* " + ci_subpath_regex(worktree, rel) + ")")
        rules.append(f"(deny file-link (subpath {quoted(target)}))")
        current = Path(worktree)
        segments = rel.split("/")
        for idx, segment in enumerate(segments):
            current = current / segment
            if idx < len(segments) - 1 and not current.exists() and not current.is_symlink():
                # Pre-create absent intermediate parent directories (invisible to
                # git status) and anchor them against rename/delete/replacement,
                # matching the existing <worktree>/.claude pattern, while keeping
                # allowed sibling children (e.g. vernant_engine/domain or
                # vernant_engine/tests) freely creatable.
                current.mkdir(parents=True, exist_ok=True)
            if current.is_dir() and not current.is_symlink():
                anchors.append(str(current))
    for rel in allowed:
        parent = Path(worktree)
        for segment in rel.split("/")[:-1]:
            parent = parent / segment
            if not parent.exists() and not parent.is_symlink():
                parent.mkdir(parents=True, exist_ok=True)
            if parent.is_dir() and not parent.is_symlink():
                anchors.append(str(parent))
        target = worktree + "/" + rel
        rules.append(f"(allow file-write* (subpath {quoted(target)}))")
        target_path = Path(target)
        if target_path.is_dir() and not target_path.is_symlink():
            anchors.append(str(target_path))
    return rules, anchors


def startup_read_rules(home):
    """Keep child login/interactive shells from re-running operator loaders.

    PATH is inherited from the launch; this does not return early from or edit
    the operator's profile. Resolve symlinks as well as denying original names.
    Alternate explicit loader files are not a general read-isolation guarantee.
    """
    roots = {str(Path(home)), os.environ.get("ZDOTDIR", str(Path(home)))}
    names = (".profile", ".bash_profile", ".bash_login", ".bashrc",
             ".zshenv", ".zprofile", ".zshrc", ".zlogin")
    paths = {str(Path(root) / name) for root in roots if root for name in names}
    paths.update("/etc/" + name for name in (
        "profile", "bashrc", "zshenv", "zprofile", "zshrc", "zlogin"))
    paths.update(value for name in ("BASH_ENV", "ENV") if (value := os.environ.get(name)))
    paths.update(canonical(path) for path in tuple(paths))
    return [f"(deny file-read-data (literal {quoted(path)}))" for path in sorted(paths)]


def worktrees(primary):
    # A projects entry that is not a repository has no worktrees; any other
    # Git failure leaves the protect list underivable and refuses the launch.
    command = ["git", "-C", primary, "rev-parse", "--git-dir"]
    inspected = subprocess.run(command, capture_output=True, text=True, env=dict(os.environ, LC_ALL="C"))
    if inspected.returncode:
        if inspected.stderr.strip() == "fatal: not a git repository (or any of the parent directories): .git":
            return []
        raise ValueError(f"project {primary}: git rev-parse --git-dir failed (exit {inspected.returncode})")
    listed = subprocess.run(["git", "-C", primary, "worktree", "list", "--porcelain"], capture_output=True, text=True)
    if listed.returncode:
        raise ValueError(f"project {primary}: git worktree list --porcelain failed (exit {listed.returncode})")
    return [canonical(line[9:]) for line in listed.stdout.splitlines() if line.startswith("worktree ")]


def task_ids(state):
    return [path.name[:-5] for path in Path(state).glob("*.meta") if re.fullmatch(TASK_ID, path.name[:-5])]


def slugs(worktree, given):
    # Claude names its per-project temp and transcript directories after the
    # working directory, with every non-alphanumeric character replaced.
    return sorted({re.sub(r"[^A-Za-z0-9]", "-", path) for path in (worktree, os.path.abspath(given))})


def child_dirs(root, keep):
    return [canonical(path) for path in Path(root).iterdir() if path.is_dir() and canonical(path) not in keep] if Path(root).is_dir() else []


def extra_links(common, gitdir, own_branch, state=None):
    """Protected shared ref and review-ledger paths that another name reaches.

    The profile denies these paths by their own name, but a write opened
    through another name for the same file is judged by that other name: a
    second hard link, or a symbolic link at the protected path or at a folder
    above it, which also makes Git read the ref from wherever it points. An
    alias that already exists when the profile is built can sit at any path the
    worker may write, so the build refuses while one exists. A HEAD that is a
    symbolic link to a refs/heads name is Git's core.preferSymlinkRefs form,
    which Git reads as the name and never follows. The task's own branch, its
    reflog and its own worktree Git directory are writable by design and are
    not checked.
    """
    root = Path(common)
    own = {root / "refs/heads" / own_branch, root / "logs/refs/heads" / own_branch} if own_branch else set()
    heads = {root / "HEAD"}
    paths = [root / name for name in ("packed-refs", "HEAD", "index", "commondir", "refs", "logs", "logs/refs", "worktrees")]
    if state:
        paths.append(Path(state) / "review-records.jsonl")
    paths += [root / name for name in ("refs/fm", "refs/fm/custody", "logs/refs/fm", "logs/refs/fm/custody")]
    for folder in ("refs/heads", "logs/refs/heads", "refs/replace", "refs/fm/custody", "logs/refs/fm/custody"):
        paths.append(root / folder)
        if os.path.realpath(root / folder) == str(root / folder):
            for where, folders, names in os.walk(root / folder):
                paths += [Path(where) / name for name in folders + names]
    if os.path.realpath(root / "worktrees") == str(root / "worktrees"):
        for linked in sorted((root / "worktrees").glob("*")):
            if str(linked) != gitdir:
                heads.add(linked / "HEAD")
                paths += [linked] + [linked / name for name in ("HEAD", "index", "commondir")]
    found = []
    for path in paths:
        try:
            info = path.lstat()
        except OSError:
            continue
        if path in own:
            continue
        if stat.S_ISLNK(info.st_mode):
            target = os.readlink(path)
            if path in heads and target.startswith("refs/heads/") and not subprocess.run(
                    ["git", "check-ref-format", target], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
                continue
            found.append((path, f"symbolic link to {target}"))
        elif stat.S_ISREG(info.st_mode) and info.st_nlink > 1:
            found.append((path, f"{info.st_nlink} links"))
    return found


def build(args):
    if not re.fullmatch(TASK_ID, args.task):
        raise ValueError("invalid task id")
    home = canonical(Path.home())
    worktree = canonical(args.worktree)
    gitdir = canonical(subprocess.check_output(
        ["git", "-C", worktree, "rev-parse", "--absolute-git-dir"], text=True).strip())
    common = canonical(subprocess.check_output(
        ["git", "-C", worktree, "rev-parse", "--path-format=absolute", "--git-common-dir"], text=True).strip())
    if gitdir == common:
        raise ValueError("worker must use an isolated linked worktree")
    if (Path(common) / "reftable").exists():
        # Reftable keeps every branch in files this profile cannot tell apart
        # from the task's own, so a launch over it would confine nothing.
        raise ValueError("a repository with reftable ref storage cannot be confined")
    state = canonical(args.state)
    linked = extra_links(common, gitdir, args.branch, state=state)
    if linked:
        shown = ", ".join(f"{path} ({why})" for path, why in linked[:5])
        raise ValueError(
            f"protected path has another hard link or is a symbolic link, so a confined write through that other name would bypass the profile: {shown}"
            + (f" and {len(linked) - 5} more" if len(linked) > 5 else "") + "; remove the extra link or symbolic link and launch again")
    data = canonical(args.data)
    data_root = str(Path(data).parent)
    protect = [canonical(path) for path in args.protect]
    deny = [canonical(Path(home) / name) for name in HARNESS_HOMES]
    deny += [canonical(args.home), canonical(args.config), data_root] + protect
    primaries = [canonical(path) for path in Path(args.projects).iterdir() if path.is_dir()] if Path(args.projects).is_dir() else []
    if Path(common).name == ".git":
        primaries.append(str(Path(common).parent))
    deny += primaries
    for primary in dict.fromkeys(primaries + [canonical(args.home)]):
        deny += [path for path in worktrees(primary) if path != worktree]
    others = [task for task in dict.fromkeys(task_ids(state) + [t for h in protect for t in task_ids(Path(h) / "state")]) if task != args.task]

    runtime, created, runtime_denied = [], [], []
    if args.harness == "omp":
        # Match omp's macOS resolver: XDG applies only on Linux; a named
        # profile selects its own agent directory instead of the override.
        profile = os.environ.get("OMP_PROFILE", os.environ.get("PI_PROFILE", "")).strip()
        if profile == "default":
            profile = ""
        if profile and (
            not re.fullmatch(r"[a-z0-9][a-z0-9._-]{0,63}", profile)
            or profile.endswith(".")
            or re.fullmatch(r"(?:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\..*)?", profile, re.IGNORECASE)
        ):
            raise ValueError("invalid omp profile spelling")
        # Node path.join keeps a leading slash in this suffix under HOME;
        # pathlib's / operator would instead discard HOME for that spelling.
        base_config = Path(home + "/" + (os.environ.get("PI_CONFIG_DIR") or ".omp"))
        config = base_config
        deny.append(canonical(base_config))
        if profile:
            config = config / "profiles" / profile
        agent = canonical(config / "agent" if profile else (args.agent_dir or os.environ.get("PI_CODING_AGENT_DIR") or config / "agent"))
        key = subprocess.check_output([
            "bun", "-e", "console.log(Bun.hash.wyhash(require('path').resolve(process.argv[1])).toString(16).padStart(16,'0'))",
            worktree,
        ], text=True).strip()
        if not re.fullmatch(r"[0-9a-f]{16}", key):
            raise ValueError("invalid omp daemon scope hash")
        deny.append(agent)
        # omp 19.4.0's claimSession resolves <base_config>/run/session-owners
        # via baseRootSubdir (even under OMP_PROFILE), creates 0-byte
        # <sessionId>.lock files with flock(2), writes and unlinks
        # <sessionId>.draft.json, and never unlinks .lock files on exit.
        # Denying unlink on *.lock and on session-owners itself preserves
        # single-writer flock arbitration across concurrent sessions.
        run_root = Path(canonical(base_config)) / "run"
        session_owners = run_root / "session-owners"
        for folder in (run_root, session_owners):
            if folder.is_symlink():
                raise ValueError(f"{folder} is a symbolic link to {os.readlink(folder)}, so a confined session lock would land "
                                 "outside the protected folder; replace it with a real folder and launch again")
            folder.mkdir(parents=True, exist_ok=True, mode=0o700)
            created.append(f"(require-all (literal {quoted(folder)}) (vnode-type DIRECTORY))")
        for entry in sorted(session_owners.iterdir()):
            try:
                info = entry.lstat()
            except FileNotFoundError:
                continue
            if stat.S_ISLNK(info.st_mode) or stat.S_ISREG(info.st_mode) and info.st_nlink > 1:
                why = f"a symbolic link to {os.readlink(entry)}" if stat.S_ISLNK(info.st_mode) else f"one of {info.st_nlink} links to its file"
                raise ValueError(f"{entry} is {why}, so a confined write through that other name would bypass the profile; "
                                 "remove it and launch again")
        session_owners = str(session_owners)
        runtime += [under(agent, r"(agent|models)\.db(-wal|-shm|-journal)?"), f"(subpath {quoted(agent + '/sessions')})",
                    f"(subpath {quoted(canonical(config / 'run/daemons' / key))})",
                    "(require-all " + under(session_owners, "[^/]+") + " (vnode-type REGULAR-FILE))"]
        runtime_denied = ["(deny file-write-unlink " + under(session_owners, r"[^/]+\.[Ll][Oo][Cc][Kk]") + ")",
                          f"(deny file-write-unlink (literal {quoted(session_owners)}))",
                          f"(deny file-link (subpath {quoted(session_owners)}))"]
        harness_protected = []
    else:
        claude = canonical(args.agent_dir or os.environ.get("CLAUDE_CONFIG_DIR") or "~/.claude")
        deny.append(claude)
        # Session-owned runtime state is granted for this worker's own session
        # id only, so other sessions' transcripts, edit backups, task lists and
        # hook environments stay protected.
        session = args.claude_session or ""
        if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", session):
            raise ValueError("a confined Claude worker needs its lowercase --claude-session UUID")
        # Claude's .claude.json carries user-scoped MCP server commands that
        # later unconfined sessions run, so it stays protected in both layouts.
        runtime += [under(claude, r"history\.jsonl(\.lock(/.*)?)?")]
        runtime += [f"(subpath {quoted(claude + '/' + name)})"
                    for name in ("backups", "statsig", "debug", "session-env/" + session, "file-history/" + session, "tasks/" + session)]
        # The transcript container holds other sessions' transcripts, so the
        # worker may create it as a folder but never rename or delete it.
        for slug in slugs(worktree, args.worktree):
            project = claude + "/projects/" + slug
            created.append(f"(require-all (literal {quoted(project)}) (vnode-type DIRECTORY))")
            runtime += [f"(literal {quoted(project + '/' + session + '.jsonl')})", f"(subpath {quoted(project + '/' + session)})"]
        harness_protected = [under(claude, r"projects/[^/]+/memory(/.*)?")]

    deny = list(dict.fromkeys(deny))
    lines = ["(version 1)", "(allow default)"]
    lines += [f"(deny file-write* (subpath {quoted(path)}))" for path in deny]
    # Shared roots inside protected assets that the worker's ordinary tools
    # write: the home state directory (procevent, friction and fleet ledgers)
    # and its own repository's shared Git directory (objects, remote-tracking
    # refs, stash, config).
    for root in (state, common):
        lines.append(f"(allow file-write* (subpath {quoted(root)}))")
    # Every task's metadata and relaunch records decide its next launch's
    # confinement, so they stay protected whenever the task was created.
    lines.append("(deny file-write* " + under(state, r"[^/]+\.(meta|control-relaunch)(\.[^/]*)?(/.*)?") + ")")
    lines.append("(deny file-write* " + under(state, r"[^/]+\.skill-picker(/.*)?") + ")")
    lines.append("(deny file-write* " + under(state, re.escape(args.task) + r"\..*") + ")")
    lines.append(f"(deny file-write* (literal {quoted(state + '/jev-guard.jsonl')}))")
    # The standalone landing loop keeps its lock and durable state under
    # state/.landing-loop/; confined workers must never write there.
    lines.append(f"(deny file-write* (subpath {quoted(state + '/.landing-loop')}))")
    lines.append(f"(deny file-write* (literal {quoted(state + '/review-records.jsonl')}))")
    lines.append("(deny file-write* " + under(state, r"\.review-carry-[^/]*(/.*)?") + ")")
    # No task operation writes a replace ref, and one changes what a commit
    # holds for every Git command in the primary checkout.
    git_shared = [str(Path(common) / name) for name in ("worktrees", "refs/heads", "logs/refs/heads", "refs/replace")]
    lines += [f"(deny file-write* (subpath {quoted(path)}))" for path in git_shared]
    # The primary checkout's own HEAD and index live in the shared Git directory.
    for name in ("HEAD", "HEAD.lock", "index", "index.lock"):
        lines.append(f"(deny file-write* (literal {quoted(Path(common) / name)}))")
    # A branch Git has packed exists only as a line in packed-refs, which the
    # refs/heads rules above never see. Git rewrites the file through
    # packed-refs.new and a rename onto packed-refs, so refusing both paths
    # refuses a write by name, a rename-over and the creation of a new link to
    # the file. An existing second hard link to the file, or a symbolic link at
    # it, reaches the file by another name, so the build refuses while one
    # exists (extra_links above). An unconfined actor can still add one after
    # the build, though that actor could write the file directly, and other
    # projects' and gate repositories' Git directories are not scanned for one.
    # packed-refs.lock stays writable: Git takes it to delete any ref, the
    # task's own archives included, and holding it changes no ref. Deleting a
    # packed ref, pruning one and gc's pack-refs step rewrite the file, so they
    # fail here; fm-spawn.sh sets fetch.prune=false for the confined launch so a
    # plain fetch prunes nothing.
    for name in ("packed-refs", "packed-refs.new"):
        lines.append(f"(deny file-write* (literal {quoted(Path(common) / name)}))")
    # A commondir file makes the primary checkout read every ref from the Git
    # directory it names, and a reftable folder holds every ref once the
    # writable config selects reftable storage. Both denies cover only these
    # default locations: an extensions.refStorage path in the writable config
    # still sends ref reads to a folder this profile does not name.
    lines.append(f"(deny file-write* (literal {quoted(Path(common) / 'commondir')}))")
    lines.append(f"(deny file-write* (subpath {quoted(Path(common) / 'reftable')}))")
    # Other tasks' state records and temp roots: /tmp/fm-<id>, its launch
    # sibling /tmp/fm-<id>+<token>, and ~/tmp entries whose name carries the id.
    tmp = canonical("/tmp")
    home_tmp = {task: "(deny file-write* " + under(home + "/tmp", "[^/]*" + re.escape(task) + "[^/]*(/.*)?") + ")" for task in others}
    for task in others:
        lines.append("(deny file-write* " + under(state, re.escape(task) + r"\..*") + ")")
        lines.append("(deny file-write* " + under(tmp, "fm-" + re.escape(task) + r"(\+[^/]*)?(/.*)?") + ")")
    # Claude's shared per-user temp root holds one directory per session
    # working directory; only this worker's own directory stays writable.
    claude_tmp = tmp + "/claude-" + str(os.getuid())
    own_slugs = {claude_tmp + "/" + slug for slug in slugs(worktree, args.worktree)}
    claude_children = child_dirs(claude_tmp, own_slugs)
    lines.append("(deny file-write* " + under(claude_tmp, "[^/]+/.*") + ")")
    # An entry carrying this task's id stays its own even when a shorter
    # foreign id is part of that id; every other foreign entry stays protected.
    lines += [rule for task, rule in home_tmp.items() if task in args.task]
    lines.append("(allow file-write* " + under(home + "/tmp", "[^/]*" + re.escape(args.task) + "[^/]*(/.*)?") + ")")
    lines += [rule for task, rule in home_tmp.items() if task not in args.task]
    for root in (worktree, gitdir, data, *sorted(own_slugs)):
        lines.append(f"(allow file-write* (subpath {quoted(root)}))")
    # Never allow a confined worker to create nested Claude worktrees inside
    # its assigned worktree/slot (which duplicates .venv/graft and leaves
    # locked nested copies). Ensure <worktree>/.claude exists as a real
    # directory at build time (an empty directory is invisible to git status)
    # and anchor it against rename, deletion, and replacement, while keeping
    # other files under <worktree>/.claude/ writable.
    nested_worktrees = [worktree + "/.claude/worktrees"]
    wt_claude = Path(worktree) / ".claude"
    if wt_claude.is_symlink():
        nested_worktrees.append(canonical(wt_claude) + "/worktrees")
    elif not wt_claude.exists():
        wt_claude.mkdir(exist_ok=True)
    wt_nested = Path(worktree) / ".claude/worktrees"
    if wt_nested.is_symlink():
        nested_worktrees.append(canonical(wt_nested))
    for path in dict.fromkeys(nested_worktrees):
        lines.append(f"(deny file-write* (subpath {quoted(path)}))")
    lines.append("(deny file-write* " + under(
        worktree, r"\.[Cc][Ll][Aa][Uu][Dd][Ee]/[Ww][Oo][Rr][Kk][Tt][Rr][Ee][Ee][Ss](/.*)?") + ")")
    role_rules, role_anchors = role_confinement_rules(worktree, getattr(args, "role", "ship"))
    lines += role_rules
    # The home duration ledger, its lock and its compaction scratch file.
    for name in ("", ".lock", ".compact"):
        lines.append(f"(allow file-write* (literal {quoted(data_root + '/command-durations.jsonl' + name)}))")
    for record in WORKER_RECORDS + ((r"skill-picker(/.*)?",) if args.skill_picker else ()):
        lines.append("(allow file-write* " + under(state, re.escape(args.task + ".") + record) + ")")
    # A task's declared branch and its atomic lock/reflog are separate from
    # other tasks' branches in the same shared refs directory.
    if args.branch:
        subprocess.run(["git", "check-ref-format", "--branch", args.branch],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        ref = "refs/heads/" + args.branch
        for path in (Path(common) / ref, Path(common) / "logs" / ref):
            # Git must create only the declared ref and atomic lock, not gain
            # write permission to the shared parent of other tasks' refs.
            path.parent.mkdir(parents=True, exist_ok=True)
            for suffix in ("", ".lock"):
                lines.append(f"(allow file-write* (literal {quoted(str(path) + suffix)}))")
    lines.append("(deny file-write* " + under(common, r"(logs/)?refs/fm/custody(/.*)?") + ")")
    custody_root = regex("^" + re.escape(common) + "/(logs/)?refs/fm/custody$")
    lines.append(f"(allow file-write-create (require-all {custody_root} (vnode-type DIRECTORY)))")
    lines.append(f"(allow file-write-mode {custody_root})")
    own_custody = r"(logs/)?refs/fm/custody/" + re.escape(args.task)
    lines.append("(allow file-write-create (require-all " + under(common, own_custody + r"(/.*)?") + " (require-not (vnode-type SYMLINK))))")
    lines.append("(allow file-write-mode (require-all " + under(common, own_custody + r"(/.*)?") + " (vnode-type DIRECTORY)))")
    lines.append("(allow file-write* " + under(common, own_custody + r"/.*\.lock") + ")")
    lines.append("(deny file-link " + under(common, r"(logs/)?refs/fm/custody(/.*)?") + ")")
    packed_custody = []
    try:
        for packed_line in (Path(common) / "packed-refs").read_text().splitlines():
            name = packed_line.partition(" ")[2]
            if name.startswith(f"refs/fm/custody/{args.task}/"):
                packed_custody.append(name)
    except OSError:
        pass
    for name in packed_custody:
        for prefix in ("", "logs/"):
            for suffix in ("", ".lock"):
                lines.append(f"(deny file-write* (literal {quoted(str(Path(common) / (prefix + name) ) + suffix)}))")
    lines += [f"(allow file-write* {item})" for item in runtime]
    lines += [f"(allow file-write-create {item})" for item in created]
    lines += runtime_denied
    lines += [f"(deny file-write* {item})" for item in harness_protected]
    # A protected folder, a folder holding protected entries, and every folder
    # above them refuse rename and deletion; creating children stays allowed.
    anchors = deny + git_shared + claude_children + [state, common, home + "/tmp", claude_tmp, worktree] + role_anchors
    if wt_claude.is_dir() and not wt_claude.is_symlink():
        anchors.append(str(wt_claude))
    fixed = []
    for anchor in anchors:
        path = Path(anchor)
        fixed += ([str(path)] if path.is_dir() else []) + [str(parent) for parent in path.parents if str(parent) != "/"]
    lines += [f"(deny file-write* (literal {quoted(path)}))" for path in dict.fromkeys(fixed)]
    lines.append(f"(deny file-write* (literal {quoted(str(wt_claude))}))")
    lines.append("(deny file-write-create (require-all " + regex(
        "^" + re.escape(common) + "/(logs/)?refs/fm(/custody)?$") + " (require-not (vnode-type DIRECTORY))))")
    for prefix in ("", "logs/"):
        for name in ("refs/fm", "refs/fm/custody"):
            lines.append(f"(deny file-write-unlink (literal {quoted(str(Path(common) / (prefix + name)))}))")
    lines += startup_read_rules(home)
    Path(args.profile).write_text("\n".join(lines) + "\n")


def check_active(state, task):
    """The child inherits the guard's sandbox; an environment label alone proves nothing."""
    if sys.platform != "darwin" or not re.fullmatch(TASK_ID, task):
        return 1
    try:
        import ctypes
        target = Path(state).resolve() / (task + ".meta")
        if not stat.S_ISREG(target.lstat().st_mode):
            return 1
        library = ctypes.CDLL("/usr/lib/libsandbox.dylib", use_errno=True)
        check = library.sandbox_check
        check.restype = ctypes.c_int
        # sandbox_check is variadic; declare only its three fixed arguments.
        check.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int]
        if check(os.getpid(), None, 0) != 1:
            return 1
        # SANDBOX_FILTER_PATH = 1. Only an explicit deny is proof, not an error.
        return 0 if all(check(os.getpid(), operation, 1, ctypes.c_char_p(os.fsencode(target))) == 1
                        for operation in (b"file-write-data", b"file-write-unlink")) else 1
    except (OSError, AttributeError, ValueError):
        return 1


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "--check-active":
        return check_active(sys.argv[2], sys.argv[3])
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("worktree", "home", "config", "projects", "data", "state", "task", "profile"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--harness", choices=("omp", "claude"), required=True)
    parser.add_argument("--role", choices=("ship", "spec", "builder"), default="ship")
    parser.add_argument("--agent-dir")
    parser.add_argument("--branch", default="")
    parser.add_argument("--claude-session")
    parser.add_argument("--skill-picker", action="store_true")
    parser.add_argument("--protect", action="append", default=[])
    args = parser.parse_args()
    try:
        build(args)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"error: cannot prepare worker write confinement: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
