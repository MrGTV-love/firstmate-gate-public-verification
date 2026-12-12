#!/usr/bin/env python3
"""Replay only a stacked child's commits onto the target after its parent squash.

After a parent PR is squash-merged, the child's original history still carries
the replaced parent commits.  Landing that head against the new target would
reintroduce parent work.  This tool proves the squash with immutable Git
objects, replays only the child delta from its actual fork point, verifies that
every child commit and only child paths survived, and leaves the original refs
untouched.

Usage
  fm-pr-rebase-child.py --repo REPO --onto SHA --parent-tip SHA \
      --parent-squash SHA --fork-point SHA --child-head SHA [--branch NAME] [--json]
  fm-pr-rebase-child.py ... --branch fm/replay-... --publish \
      --remote origin --base main --original-pr URL [--pr-repo OWNER/REPO] ... [--json]

Required immutable proof:
  --onto            current target commit tip (main after the squash)
  --parent-tip      pre-squash parent PR head
  --parent-squash   single-parent squash commit on the target
  --fork-point      child's actual merge base with the parent head
  --child-head      original child PR head

The default is a proof-only run: the replay happens in a throwaway worktree,
no branch is created and no ref or remote changes.  --branch creates one fresh
local working ref under fm/ or repair/ at the verified result and fails if that
ref already exists.  --publish additionally pushes that fresh ref without force
and opens a replacement PR to main through gh; it requires the fresh ref, base,
original PR reference and either a GitHub remote URL or --pr-repo.

The original parent, child and target refs are never modified, rewritten,
deleted or force-pushed.  Exit 0 means the proof and any requested publication
completed; 2 is a usage error; 3 is a refusal.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

EXIT_VERIFIED = 0
EXIT_REFUSED = 3
SHA = re.compile(r"^[0-9a-f]{40}$")
GITHUB_REMOTE = re.compile(r"(?:^|[@:/])github\.com[:/]([^/]+)/([^/]+?)(?:\.git)?$")
PR_URL = re.compile(r"^https://github\.com/[^/\s]+/[^/\s]+/pull/\d+$")
WORKING_REF = re.compile(r"^(?:fm|repair)/[A-Za-z0-9._/-]+$")
PROTECTED_TARGET = re.compile(r"^main$")


class Refusal(Exception):
    """A verified, actionable refusal; nothing user-visible was mutated."""


def _run(repo: Path, *args: str, check: bool = True, input_text: str | None = None) -> subprocess.CompletedProcess:
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), *args],
            input=input_text,
            text=True,
            capture_output=True,
            env=dict(os.environ, GIT_TERMINAL_PROMPT="0"),
        )
    except OSError as exc:
        raise Refusal(f"could not run git: {exc}") from exc
    if check and proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip() or f"exit {proc.returncode}"
        raise Refusal(f"git {' '.join(args)} failed: {detail}")
    return proc


def _out(repo: Path, *args: str) -> str:
    return _run(repo, *args).stdout.strip()


def _commit(repo: Path, value: str, label: str) -> str:
    if not SHA.fullmatch(value or ""):
        raise Refusal(
            f"{label} must be an immutable lowercase 40-character commit SHA, not a mutable ref; "
            f"resolve it once, pass that SHA and retry"
        )
    proc = _run(repo, "rev-parse", "--verify", f"{value}^{{commit}}", check=False)
    resolved = proc.stdout.strip() if proc.returncode == 0 else ""
    if resolved != value:
        raise Refusal(f"{label} {value!r} is not a commit in this repository; fetch it and retry")
    return value


def _ancestor(repo: Path, ancestor: str, descendant: str) -> bool:
    proc = _run(repo, "merge-base", "--is-ancestor", ancestor, descendant, check=False)
    if proc.returncode not in (0, 1):
        raise Refusal(
            f"cannot prove ancestry {ancestor} -> {descendant}: {(proc.stderr or proc.stdout).strip() or 'git failed'}"
        )
    return proc.returncode == 0


def _paths(repo: Path, before: str, after: str) -> set[str]:
    raw = _run(
        repo,
        "diff",
        "--name-only",
        "-z",
        "--no-renames",
        "--no-ext-diff",
        "--no-textconv",
        before,
        after,
    ).stdout
    return {value for value in raw.split("\0") if value}


def _tree(repo: Path, commit: str) -> str:
    value = _out(repo, "rev-parse", f"{commit}^{{tree}}")
    if not SHA.fullmatch(value):
        raise Refusal(f"could not read the tree of {commit}; refresh the Git objects and retry")
    return value


def _blob(repo: Path, commit: str, path: str) -> str | None:
    proc = _run(repo, "rev-parse", "--verify", "--quiet", f"{commit}:{path}", check=False)
    if proc.returncode != 0:
        return None
    value = proc.stdout.strip()
    return value or None


def _merge_tree(repo: Path, base: str, branch: str) -> str:
    proc = _run(repo, "merge-tree", "--write-tree", "--no-messages", base, branch, check=False)
    if proc.returncode != 0:
        detail = (proc.stdout or proc.stderr).strip().splitlines()
        first = detail[0] if detail else f"exit {proc.returncode}"
        raise Refusal(
            f"cannot prove the parent squash: merging its parent {base} with pre-squash parent tip {branch} "
            f"conflicts ({first}). Refresh the parent history or replay from the true merge base and retry"
        )
    tree = proc.stdout.strip().splitlines()[0] if proc.stdout.strip() else ""
    if not SHA.fullmatch(tree):
        raise Refusal("git merge-tree did not return a usable tree; refresh Git and retry")
    return tree


def _patch_id(repo: Path, commit: str) -> str | None:
    patch = _run(
        repo,
        "show",
        "--pretty=format:",
        "--patch",
        "--binary",
        "--no-renames",
        "--no-ext-diff",
        "--no-textconv",
        commit,
    ).stdout
    if not patch.strip():
        return None
    proc = _run(repo, "patch-id", "--stable", input_text=patch)
    fields = proc.stdout.split()
    if not fields:
        raise Refusal(f"could not compute a stable patch id for commit {commit}")
    return fields[0]


def _commit_list(repo: Path, args: list[str]) -> list[str]:
    values = [line for line in _out(repo, *args).splitlines() if line]
    for value in values:
        if not SHA.fullmatch(value):
            raise Refusal(f"git returned an invalid commit id {value!r}; refresh the repository and retry")
    return values


def _is_empty(repo: Path, commit: str) -> bool:
    parents = _out(repo, "rev-list", "--parents", "-n", "1", commit).split()
    if len(parents) != 2:
        raise Refusal(f"child commit {commit} does not have exactly one parent; replay lineage is ambiguous")
    return _run(repo, "diff", "--quiet", parents[1], commit, check=False).returncode == 0


def _parent_count(repo: Path, commit: str) -> list[str]:
    values = _out(repo, "rev-list", "--parents", "-n", "1", commit).split()
    if not values or values[0] != commit:
        raise Refusal(f"could not read the parents of {commit}; refresh the repository and retry")
    return values[1:]


def _fresh_branch(repo: Path, branch: str) -> None:
    if not WORKING_REF.fullmatch(branch):
        raise Refusal(
            f"fresh working ref {branch!r} must live under fm/ or repair/ and contain only Git-safe characters; "
            f"choose a new name and retry"
        )
    if _run(repo, "check-ref-format", "--branch", branch, check=False).returncode != 0:
        raise Refusal(f"fresh working ref {branch!r} is not a valid branch name; choose another and retry")
    if _run(repo, "show-ref", "--verify", "--quiet", f"refs/heads/{branch}", check=False).returncode == 0:
        raise Refusal(
            f"local branch {branch!r} already exists; this tool never rewrites an existing ref. "
            f"Choose a new fresh working ref and retry"
        )


def _remote_branch(repo: Path, remote: str, branch: str) -> str | None:
    proc = _run(repo, "ls-remote", "--heads", remote, f"refs/heads/{branch}", check=False)
    if proc.returncode != 0:
        raise Refusal(
            f"cannot read remote {remote!r}: {(proc.stderr or proc.stdout).strip() or 'ls-remote failed'}. "
            f"Check the remote and retry"
        )
    fields = proc.stdout.split()
    if not fields:
        return None
    if len(fields) != 2 or not SHA.fullmatch(fields[0]) or fields[1] != f"refs/heads/{branch}":
        raise Refusal(f"remote {remote!r} returned unusable data for {branch!r}; refresh and retry")
    return fields[0]


def _gh_slug(repo: Path, remote: str, override: str | None) -> str:
    if override:
        if not re.fullmatch(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", override):
            raise Refusal(f"--pr-repo {override!r} is not OWNER/REPO; fix it and retry")
        return override
    proc = _run(repo, "remote", "get-url", remote, check=False)
    if proc.returncode != 0:
        raise Refusal(f"remote {remote!r} has no readable URL; pass --pr-repo OWNER/REPO and retry")
    match = GITHUB_REMOTE.search(proc.stdout.strip())
    if not match:
        raise Refusal(
            f"remote {remote!r} is not a GitHub URL; pass --pr-repo OWNER/REPO so the replacement PR targets "
            f"the intended repository, then retry"
        )
    return f"{match.group(1)}/{match.group(2)}"


def _publish(
    repo: Path,
    args: argparse.Namespace,
    branch: str,
    result_head: str,
    child_head: str,
    parent_tip: str,
    fork_point: str,
    source: list[str],
) -> dict:
    if not args.base:
        raise Refusal("--publish requires --base main")
    if not PROTECTED_TARGET.fullmatch(args.base):
        raise Refusal(
            f"--base {args.base!r} is not the protected main destination; a replacement PR must target main, so retry with --base main"
        )
    if not args.original_pr or not args.original_pr.strip():
        raise Refusal("--publish requires --original-pr so the replacement PR links the original")
    if shutil.which(args.gh) is None:
        raise Refusal(
            f"gh executable {args.gh!r} was not found; nothing was pushed. Install gh or pass --gh and retry"
        )
    remote_head = _remote_branch(repo, args.remote, branch)
    if remote_head is not None:
        raise Refusal(
            f"remote {args.remote!r} already has {branch!r} at {remote_head}; this tool never overwrites or force-pushes. "
            f"Choose a new fresh working ref and retry"
        )
    slug = _gh_slug(repo, args.remote, args.pr_repo)

    local_head = _out(repo, "rev-parse", f"refs/heads/{branch}")
    if local_head != result_head:
        raise Refusal(
            f"fresh branch {branch!r} moved from the verified result {result_head} to {local_head}; "
            f"nothing was pushed. Re-run the proof and retry"
        )

    push = _run(
        repo,
        "push",
        "--porcelain",
        args.remote,
        f"refs/heads/{branch}:refs/heads/{branch}",
        check=False,
    )
    if push.returncode != 0:
        raise Refusal(
            f"push of fresh ref {branch!r} to {args.remote!r} failed without force: "
            f"{(push.stderr or push.stdout).strip() or 'push rejected'}. The original refs are unchanged"
        )
    published = _remote_branch(repo, args.remote, branch)
    if published != result_head:
        raise Refusal(
            f"remote {args.remote!r} reports {branch!r} at {published}, not the verified {result_head}; "
            f"do not open the replacement PR until the ref is re-read"
        )

    linkage = [
        f"Replacement for {args.original_pr.strip()}.",
        "Only child commits were replayed after the parent squash-merge; the original refs are preserved.",
        f"Verified replay: fork point {fork_point}, child head {child_head}, parent tip {parent_tip}.",
        f"Child commits: {' '.join(source)}",
    ]
    body = (args.body.strip() + "\n\n" if args.body else "") + "\n".join(linkage)
    title = args.title.strip() if args.title else f"Replay child-only commits onto {args.base}"
    command = [
        args.gh,
        "pr",
        "create",
        "--repo",
        slug,
        "--base",
        args.base,
        "--head",
        branch,
        "--title",
        title,
        "--body",
        body,
    ]
    try:
        created = subprocess.run(
            command,
            text=True,
            capture_output=True,
            env=dict(os.environ, GH_PROMPT_DISABLED="1"),
        )
    except OSError as exc:
        raise Refusal(
            f"pushed fresh ref {branch!r}, but could not run {args.gh!r} to open the replacement PR: {exc}. "
            f"The original refs are unchanged"
        ) from exc
    if created.returncode != 0:
        raise Refusal(
            f"pushed fresh ref {branch!r}, but opening the replacement PR failed: "
            f"{(created.stderr or created.stdout).strip() or 'gh pr create failed'}. The original refs are unchanged"
        )
    urls = [line.strip() for line in created.stdout.splitlines() if PR_URL.fullmatch(line.strip())]
    if not urls:
        raise Refusal(
            f"pushed fresh ref {branch!r}, but gh did not report a GitHub pull request URL; "
            f"open the replacement PR for {branch!r} by hand and link {args.original_pr.strip()}"
        )
    return {
        "remote": args.remote,
        "branch": branch,
        "base": args.base,
        "repository": slug,
        "url": urls[0],
        "original": args.original_pr.strip(),
    }


def _replay(args: argparse.Namespace) -> dict:
    repo = Path(args.repo).expanduser().resolve()
    top = _run(repo, "rev-parse", "--show-toplevel", check=False)
    if top.returncode != 0:
        raise Refusal(f"{repo} is not a Git working tree; pass --repo and retry")
    repo = Path(top.stdout.strip())

    onto = _commit(repo, args.onto, "--onto")
    parent_tip = _commit(repo, args.parent_tip, "--parent-tip")
    parent_squash = _commit(repo, args.parent_squash, "--parent-squash")
    fork_point = _commit(repo, args.fork_point, "--fork-point")
    child_head = _commit(repo, args.child_head, "--child-head")

    if fork_point == child_head:
        raise Refusal("the child has no commits after its fork point; nothing can be replayed")
    if not _ancestor(repo, fork_point, parent_tip):
        raise Refusal(f"fork point {fork_point} is not an ancestor of parent tip {parent_tip}; lineage is wrong")
    if not _ancestor(repo, fork_point, child_head):
        raise Refusal(f"fork point {fork_point} is not an ancestor of child head {child_head}; lineage is wrong")
    actual_fork = _out(repo, "merge-base", child_head, parent_tip)
    if actual_fork != fork_point:
        raise Refusal(
            f"--fork-point {fork_point} is not the child's actual merge base with the parent ({actual_fork}); "
            f"replay from the true fork point and retry"
        )

    squash_parents = _parent_count(repo, parent_squash)
    if len(squash_parents) != 1:
        raise Refusal(
            f"--parent-squash {parent_squash} has {len(squash_parents)} parents, not one; it is not a squash landing. "
            f"Replay is only for a squash-replaced parent"
        )
    squash_parent = squash_parents[0]
    if not _ancestor(repo, parent_squash, onto):
        raise Refusal(
            f"--onto {onto} does not contain the parent squash {parent_squash}; pass the current target after the "
            f"squash and retry"
        )
    merged_tree = _merge_tree(repo, squash_parent, parent_tip)
    squash_tree = _tree(repo, parent_squash)
    if merged_tree != squash_tree:
        raise Refusal(
            f"parent squash {parent_squash} tree {squash_tree} does not match the merge of its parent {squash_parent} "
            f"with the pre-squash parent tip {parent_tip} ({merged_tree}); --parent-tip or --parent-squash is wrong"
        )
    squash_paths = _paths(repo, squash_parent, parent_squash)

    merge_commits = _commit_list(repo, ["rev-list", "--merges", f"{fork_point}..{child_head}"])
    if merge_commits:
        raise Refusal(
            f"child history contains merge commit(s) {', '.join(merge_commits)}; replay lineage is ambiguous. "
            f"Replay only a linear child commit series"
        )
    source = _commit_list(repo, ["rev-list", "--reverse", "--topo-order", f"{fork_point}..{child_head}"])
    if not source:
        raise Refusal("the child has no linear commits after its fork point; nothing can be replayed")
    child_paths = _paths(repo, fork_point, child_head)
    if not child_paths:
        raise Refusal("the child delta changes no paths; it is not substantive and cannot be replayed as child work")
    parent_only = squash_paths - child_paths

    parent_commits = _commit_list(repo, ["rev-list", "--no-merges", f"{squash_parent}..{parent_tip}"])
    parent_ids = {commit: _patch_id(repo, commit) for commit in parent_commits}
    child_ids: dict[str, str] = {}
    for commit in source:
        if _is_empty(repo, commit):
            raise Refusal(
                f"child commit {commit} is empty and cannot be preserved by replay; drop it from the authored history "
                f"or replay a meaningful commit"
            )
        patch_id = _patch_id(repo, commit)
        if not patch_id:
            raise Refusal(f"child commit {commit} has no stable patch id; replay cannot prove preservation")
        if patch_id in child_ids:
            raise Refusal(
                f"child commits {child_ids[patch_id]} and {commit} are patch-identical; replay would not preserve "
                f"each commit distinctly. Rewrite the child history and retry"
            )
        overlap = [other for other, other_id in parent_ids.items() if other_id == patch_id]
        if overlap:
            raise Refusal(
                f"child commit {commit} is patch-identical to parent commit {overlap[0]}; the child history already "
                f"carries parent work, so lineage is ambiguous and replay would leak a parent-only change"
            )
        child_ids[patch_id] = commit

    workdir = Path(tempfile.mkdtemp(prefix="fm-pr-rebase-child-"))
    worktree = workdir / "tree"
    records: list[dict] = []
    try:
        _run(repo, "worktree", "add", "--detach", str(worktree), onto)
        previous = onto
        for commit in source:
            picked = _run(worktree, "cherry-pick", "--no-gpg-sign", commit, check=False)
            if picked.returncode != 0:
                conflicts = _run(worktree, "diff", "--name-only", "--diff-filter=U", check=False).stdout.split()
                _run(worktree, "cherry-pick", "--abort", check=False)
                if conflicts:
                    raise Refusal(
                        f"replay conflict applying child commit {commit} on {onto} at {', '.join(conflicts)}; "
                        f"resolve the authored child change locally and retry. Nothing was published"
                    )
                detail = (picked.stderr or picked.stdout).strip() or "cherry-pick failed"
                raise Refusal(f"cannot replay child commit {commit}: {detail}. Nothing was published")
            result_head = _out(worktree, "rev-parse", "HEAD")
            if _out(worktree, "rev-parse", "HEAD^") != previous:
                raise Refusal("replay produced a non-linear commit chain; stop and inspect the child history")
            result_id = _patch_id(worktree, result_head)
            expected = next((patch_id for patch_id, source in child_ids.items() if source == commit), None)
            if result_id != expected:
                raise Refusal(
                    f"replayed commit {result_head} from child {commit} has patch id {result_id}, "
                    f"not the authored {expected}; replay altered child work, so nothing was published"
                )
            records.append(
                {
                    "source": commit,
                    "result": result_head,
                    "patch_id": result_id,
                    "subject": _out(worktree, "show", "-s", "--format=%s", commit),
                }
            )
            previous = result_head
        result_head = previous
        count = int(_out(worktree, "rev-list", "--count", f"{onto}..{result_head}"))
        if count != len(source):
            raise Refusal(
                f"replay produced {count} commits from {len(source)} authored child commits; commits were dropped"
            )
        result_paths = _paths(worktree, onto, result_head)
        if result_paths != child_paths:
            missing = sorted(child_paths - result_paths)
            extra = sorted(result_paths - child_paths)
            raise Refusal(
                f"replayed delta changes {sorted(result_paths)}, not the authored child paths {sorted(child_paths)} "
                f"(missing {missing}, extra {extra}); refusing to publish a leaked or dropped child delta"
            )
        for path in sorted(parent_only):
            if _run(worktree, "diff", "--quiet", onto, result_head, "--", path, check=False).returncode != 0:
                raise Refusal(
                    f"replayed result changes parent-only path {path}; the parent squash must remain untouched"
                )
        result_tree = _tree(worktree, result_head)
        branch = args.branch
        if branch:
            _fresh_branch(repo, branch)
            _run(repo, "branch", branch, result_head)
            if _out(repo, "rev-parse", f"refs/heads/{branch}") != result_head:
                raise Refusal(f"branch {branch!r} did not resolve to the verified result; nothing was published")
    finally:
        removed = _run(repo, "worktree", "remove", "--force", str(worktree), check=False)
        if removed.returncode != 0:
            shutil.rmtree(worktree, ignore_errors=True)
            _run(repo, "worktree", "prune", check=False)
        shutil.rmtree(workdir, ignore_errors=True)

    replacement = None
    if args.publish:
        if not branch:
            raise Refusal("--publish requires --branch so the rebased commits land on a fresh working ref")
        replacement = _publish(repo, args, branch, result_head, child_head, parent_tip, fork_point, source)

    return {
        "schema": "fm-stack-replay-proof.v1",
        "repo": str(repo),
        "verified": True,
        "original": {
            "onto": onto,
            "parent_tip": parent_tip,
            "parent_squash": parent_squash,
            "fork_point": fork_point,
            "child_head": child_head,
        },
        "parent": {
            "squash_parent": squash_parent,
            "tree": squash_tree,
            "paths": sorted(squash_paths),
            "only_paths": sorted(parent_only),
        },
        "child": {
            "paths": sorted(child_paths),
            "commits": records,
        },
        "result": {
            "head": result_head,
            "tree": result_tree,
            "paths": sorted(result_paths),
        },
        "branch": branch,
        "replacement": replacement,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Replay only a stacked child's commits after the parent squash-merge.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__.split("Usage", 1)[1] if "Usage" in __doc__ else None,
    )
    parser.add_argument("--repo", default=".", help="Git working tree (default: current directory)")
    parser.add_argument("--onto", required=True, help="current target commit SHA after the squash")
    parser.add_argument("--parent-tip", required=True, help="pre-squash parent PR head SHA")
    parser.add_argument("--parent-squash", required=True, help="single-parent squash commit SHA on the target")
    parser.add_argument("--fork-point", required=True, help="child's actual merge base with the parent head SHA")
    parser.add_argument("--child-head", required=True, help="original child PR head SHA")
    parser.add_argument("--branch", help="fresh local working ref under fm/ or repair/ for the verified result")
    parser.add_argument("--publish", action="store_true", help="push the fresh ref without force and open the replacement PR")
    parser.add_argument("--remote", default="origin", help="Git remote for --publish (default: origin)")
    parser.add_argument("--base", help="protected replacement PR base (main)")
    parser.add_argument("--original-pr", help="original PR URL or identifier to link from the replacement")
    parser.add_argument("--pr-repo", help="OWNER/REPO for gh; inferred from the remote when omitted")
    parser.add_argument("--gh", default="gh", help="gh executable for --publish (default: gh)")
    parser.add_argument("--title", help="replacement PR title")
    bodied = parser.add_mutually_exclusive_group()
    bodied.add_argument("--body", help="replacement PR body text")
    bodied.add_argument("--body-file", help="file containing replacement PR body text")
    parser.add_argument("--json", action="store_true", help="print only the machine-readable proof")
    args = parser.parse_args(argv)

    if args.body_file:
        try:
            args.body = Path(args.body_file).read_text()
        except OSError as exc:
            print(f"error: cannot read --body-file: {exc}", file=sys.stderr)
            return EXIT_REFUSED
    if args.publish and not args.branch:
        print("error: --publish requires --branch", file=sys.stderr)
        return 2

    try:
        proof = _replay(args)
    except Refusal as exc:
        print(f"error: {exc}", file=sys.stderr)
        return EXIT_REFUSED

    if args.json:
        print(json.dumps(proof, indent=2, sort_keys=True))
        return EXIT_VERIFIED

    print(f"verified: {len(proof['child']['commits'])} child commits replayed onto {proof['original']['onto']}")
    print(f"  original child head: {proof['original']['child_head']}")
    print(f"  verified result:     {proof['result']['head']}")
    print(f"  child paths:         {', '.join(proof['child']['paths'])}")
    print(f"  parent-only paths untouched: {', '.join(proof['parent']['only_paths']) or '(none)'}")
    if proof["branch"]:
        print(f"  fresh branch:        {proof['branch']}")
    if proof["replacement"]:
        print(f"  replacement PR:      {proof['replacement']['url']}")
    print("original refs preserved; no force was used")
    return EXIT_VERIFIED


if __name__ == "__main__":
    sys.exit(main())
