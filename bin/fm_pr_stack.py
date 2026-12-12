#!/usr/bin/env python3
"""Verify that a same-head PR retarget no longer carries a squash-replaced parent.

The trusted merge client calls::

    verify_retarget(api, pr, previous_ref)

``api`` is the caller's relative GitHub REST reader.  It accepts a repository
endpoint such as ``pulls/9/files``, a leading ``/`` for a global endpoint, and
``''`` for the repository object.  ``paginate=True`` returns one flattened
list; ``allow_404=True`` returns ``None`` instead of raising on a 404.

``pr`` is the REST pull object for the candidate and ``previous_ref`` is the
base branch name the PR targeted before its latest ``edited`` base change.
The function returns a proof dictionary when the retarget is safe and raises
``ValueError`` with an actionable diagnosis when it is not, or when trusted
GitHub history cannot establish the answer.

A retarget is blocked when the prior target was squash- or rebase-merged into
the new base and the PR head still descends from a commit that lived only on
that replaced parent branch.  Such a head is an unrebased intermediate: the
squash discarded the parent commits, so the apparent PR diff reintroduces the
parent work.  A same-head retarget with no inherited squashed parent, or one
whose child commits were replayed onto the new base, is allowed.

The module is stdlib-only and imports no other Firstmate module.  It never
mutates GitHub or any ref; every fact comes from the caller's read-only API.
"""

from __future__ import annotations

from urllib.parse import quote

SCHEMA = "fm-retarget-proof.v1"
COMPARE_STATUSES = frozenset({"ahead", "behind", "diverged", "identical"})
SHA_LENGTH = 40


def _require(condition: object, reason: str) -> None:
    if not condition:
        raise ValueError(reason)


def _sha(value: object, label: str) -> str:
    _require(
        isinstance(value, str)
        and len(value) == SHA_LENGTH
        and all(ch in "0123456789abcdef" for ch in value),
        f"{label} is missing or is not a lowercase 40-character commit SHA; refresh the PR and retry",
    )
    return value  # type: ignore[return-value]


def _branch(value: object, label: str) -> str:
    _require(isinstance(value, str) and value.strip(), f"{label} is missing; refresh the PR and retry")
    name = value.strip()  # type: ignore[union-attr]
    if name.startswith("refs/heads/"):
        name = name[len("refs/heads/") :]
    owner, separator, tail = name.partition(":")
    if separator and owner and tail:
        name = tail
    _require(
        bool(name) and not name.startswith("-") and not name.startswith("/") and not name.endswith("/"),
        f"{label} {value!r} is not a usable branch name; refresh the PR and retry",
    )
    return name


def _positive_int(value: object, label: str) -> int:
    _require(
        type(value) is int and value > 0,
        f"{label} is missing or invalid; refresh the PR and retry",
    )
    return value  # type: ignore[return-value]


def _read_pr(api, number: int) -> dict:
    try:
        live = api(f"pulls/{number}")
    except ValueError as exc:
        raise ValueError(
            f"GitHub could not read PR #{number} while verifying its retarget: {exc}; refresh the PR and retry"
        ) from exc
    _require(isinstance(live, dict), f"GitHub returned no usable PR #{number}; refresh the PR and retry")
    _require(
        _positive_int(live.get("number"), f"PR #{number} number") == number,
        f"GitHub returned PR #{live.get('number')!r} when asked for PR #{number}; refresh the PR and retry",
    )
    base = live.get("base")
    head = live.get("head")
    _require(isinstance(base, dict), f"PR #{number} has no readable base; refresh the PR and retry")
    _require(isinstance(head, dict), f"PR #{number} has no readable head; refresh the PR and retry")
    _require(
        live.get("state") == "open",
        f"PR #{number} is {live.get('state')!r}, not open; retarget verification requires an open PR",
    )
    _branch(base.get("ref"), f"PR #{number} base ref")
    _sha(base.get("sha"), f"PR #{number} base")
    _sha(head.get("sha"), f"PR #{number} head")
    return live


def _compare(api, before: str, after: str, label: str) -> tuple[str, str]:
    try:
        data = api(f"compare/{before}...{after}")
    except ValueError as exc:
        raise ValueError(
            f"GitHub could not compare {label} ({before}...{after}): {exc}; refresh the PR and retry"
        ) from exc
    _require(isinstance(data, dict), f"GitHub returned no usable comparison for {label}; refresh the PR and retry")
    status = data.get("status")
    _require(
        status in COMPARE_STATUSES,
        f"GitHub returned unknown comparison status {status!r} for {label}; refresh the PR and retry",
    )
    merge_base_row = data.get("merge_base_commit")
    _require(
        isinstance(merge_base_row, dict),
        f"GitHub returned no usable merge base for {label}; refresh the PR and retry",
    )
    merge_base = _sha(merge_base_row.get("sha"), f"{label} merge base")
    if status == "identical":
        _require(
            before == after == merge_base,
            f"GitHub's comparison for {label} is inconsistent (identical but different commits); refresh and retry",
        )
    elif status == "ahead":
        _require(
            merge_base == before,
            f"GitHub's comparison for {label} is inconsistent (ahead but merge base is not the base); refresh and retry",
        )
    elif status == "behind":
        _require(
            merge_base == after,
            f"GitHub's comparison for {label} is inconsistent (behind but merge base is not the head); refresh and retry",
        )
    else:
        _require(
            merge_base != before and merge_base != after,
            f"GitHub's comparison for {label} is inconsistent (diverged but merge base is an endpoint); refresh and retry",
        )
    return status, merge_base


def _merged_parents(api, base_ref: str, previous_ref: str, number: int) -> list[dict]:
    query = f"pulls?state=closed&base={quote(base_ref, safe='')}&per_page=100"
    try:
        rows = api(query, paginate=True)
    except ValueError as exc:
        raise ValueError(
            f"GitHub could not read merged PRs from {previous_ref!r} into {base_ref!r}: {exc}; refresh the PR and retry"
        ) from exc
    _require(
        isinstance(rows, list),
        f"GitHub returned unusable merged-PR history for {previous_ref!r} into {base_ref!r}; refresh and retry",
    )
    found: dict[int, dict] = {}
    for row in rows:
        _require(
            isinstance(row, dict),
            f"GitHub returned an unusable merged-PR row for {previous_ref!r} into {base_ref!r}; refresh and retry",
        )
        row_base = row.get("base")
        row_head = row.get("head")
        _require(isinstance(row_base, dict) and isinstance(row_head, dict), "merged PR row lacks base or head")
        _require(
            row_base.get("ref") == base_ref,
            f"GitHub returned a merged PR for a different base while checking {previous_ref!r}; refresh and retry",
        )
        if row_head.get("ref") != previous_ref or not row.get("merged_at"):
            continue
        parent_number = _positive_int(row.get("number"), f"merged parent into {base_ref!r}")
        _require(
            parent_number != number,
            f"GitHub reported PR #{number} as its own merged parent; refresh the PR and retry",
        )
        parent_head = _sha(row_head.get("sha"), f"merged parent #{parent_number} head")
        merge_commit = _sha(row.get("merge_commit_sha"), f"merged parent #{parent_number} merge commit")
        candidate = {
            "number": parent_number,
            "head": parent_head,
            "merge_commit": merge_commit,
            "merged_at": row.get("merged_at"),
        }
        prior = found.get(parent_number)
        if prior is not None:
            _require(
                prior["head"] == parent_head and prior["merge_commit"] == merge_commit,
                f"GitHub returned conflicting rows for merged parent #{parent_number}; refresh the PR and retry",
            )
        found[parent_number] = candidate
    return list(found.values())


def _merge_commit_parents(api, parent: dict) -> list[str]:
    number = parent["number"]
    commit_sha = parent["merge_commit"]
    try:
        commit = api(f"commits/{commit_sha}")
    except ValueError as exc:
        raise ValueError(
            f"GitHub could not read the merge commit {commit_sha} of merged parent #{number}: {exc}; "
            f"rebase the child onto the current base and retry"
        ) from exc
    _require(isinstance(commit, dict), f"GitHub returned no usable merge commit for parent #{number}")
    _require(
        commit.get("sha") == commit_sha,
        f"GitHub returned a different commit for merged parent #{number}; refresh the PR and retry",
    )
    rows = commit.get("parents")
    _require(
        isinstance(rows, list) and len(rows) in (1, 2),
        f"merged parent #{number} has {len(rows) if isinstance(rows, list) else 'unknown'} parents; "
        f"its landing history is ambiguous, so rebase the child onto the current base and retry",
    )
    parents: list[str] = []
    for row in rows:
        _require(
            isinstance(row, dict),
            f"merged parent #{number} has a malformed parent row; its landing history is ambiguous, "
            f"so rebase the child onto the current base and retry",
        )
        parents.append(_sha(row.get("sha"), f"parent of merge commit {commit_sha}"))
    return parents


def _proof(number: int, head: str, base_ref: str, base_sha: str, previous_ref: str, reason: str, parent: dict | None) -> dict:
    return {
        "schema": SCHEMA,
        "pr": number,
        "head": head,
        "base": base_ref,
        "base_sha": base_sha,
        "previous_ref": previous_ref,
        "verified": True,
        "reason": reason,
        "parent": parent,
    }


def verify_retarget(api, pr, previous_ref):
    """Return a proof that retargeting ``pr`` from ``previous_ref`` is safe.

    Raise ``ValueError`` when the child head still contains commits from a
    working parent that a squash or rebase landing replaced, or when GitHub
    history cannot establish the answer.  The current PR, its merged parents,
    their merge-commit parents, and the ancestry comparisons all come from the
    injected read-only API; no value supplied by the caller is trusted alone.
    """
    _require(callable(api), "verify_retarget requires a callable GitHub API reader")
    _require(isinstance(pr, dict), "verify_retarget requires the REST pull object")
    number = _positive_int(pr.get("number"), "PR number")
    base = pr.get("base")
    head = pr.get("head")
    _require(isinstance(base, dict), f"PR #{number} has no readable base")
    _require(isinstance(head, dict), f"PR #{number} has no readable head")
    base_ref = _branch(base.get("ref"), f"PR #{number} base ref")
    head_sha = _sha(head.get("sha"), f"PR #{number} head")
    previous = _branch(previous_ref, "previous retarget base")

    live = _read_pr(api, number)
    live_base = live["base"]
    live_head = live["head"]
    _require(
        live_base["ref"] == base_ref,
        f"PR #{number} now targets {live_base['ref']!r}, not {base_ref!r}; refresh the candidate and retry",
    )
    _require(
        live_head["sha"] == head_sha,
        f"PR #{number} head is now {live_head['sha']}, not {head_sha}; refresh the candidate and retry",
    )
    live_base_sha = _sha(live_base.get("sha"), f"PR #{number} current base tip")

    if previous == base_ref:
        return _proof(number, head_sha, base_ref, live_base_sha, previous, "same-target", None)

    parents = _merged_parents(api, base_ref, previous, number)
    if not parents:
        return _proof(number, head_sha, base_ref, live_base_sha, previous, "no-merged-parent", None)

    examined: list[dict] = []
    rewritten: dict[str, dict] = {}
    for parent in parents:
        merge_parents = _merge_commit_parents(api, parent)
        parent["history"] = "preserved" if len(merge_parents) == 2 else "rewritten"
        if parent["history"] == "preserved":
            _require(
                parent["head"] in merge_parents,
                f"merged parent #{parent['number']} claims a merge landing but its merge commit does not contain head "
                f"{parent['head']}; landing history is ambiguous, so rebase the child onto the current base and retry",
            )
            status, merge_base = _compare(api, parent["head"], live_base_sha, f"preserved parent #{parent['number']}")
            _require(
                status in ("ahead", "identical") and merge_base == parent["head"],
                f"merged parent #{parent['number']} head {parent['head']} is not present in {base_ref}; "
                f"refresh the PR and retry",
            )
        else:
            rewritten[parent["head"]] = parent
        examined.append(parent)

    if not rewritten:
        return _proof(
            number,
            head_sha,
            base_ref,
            live_base_sha,
            previous,
            "parent-history-preserved",
            examined[0] if len(examined) == 1 else None,
        )

    _require(
        len(rewritten) == 1,
        f"PR #{number} was retargeted from {previous!r}, but GitHub shows multiple squash- or rebase-merged parents "
        f"({', '.join('#' + str(p['number']) for p in rewritten.values())}) into {base_ref}; the inherited lineage is "
        f"ambiguous. Rebase only the child commits onto {base_ref} and open a fresh replacement PR, then retry",
    )
    parent = next(iter(rewritten.values()))

    status, merge_base = _compare(api, parent["head"], live_base_sha, f"merged parent #{parent['number']}")
    if status in ("ahead", "identical") and merge_base == parent["head"]:
        return _proof(number, head_sha, base_ref, live_base_sha, previous, "parent-head-present", parent)

    _require(
        status != "behind",
        f"merged parent #{parent['number']} head {parent['head']} contains the current {base_ref} tip {live_base_sha}; "
        f"its lineage is ambiguous, so rebase the child onto the current base and retry",
    )

    _, inherited = _compare(api, live_head["sha"], parent["head"], f"PR #{number} head against parent #{parent['number']}")
    inherited_status, inherited_base = _compare(api, inherited, live_base_sha, f"inherited commit {inherited}")
    if inherited_status in ("ahead", "identical") and inherited_base == inherited:
        return _proof(number, head_sha, base_ref, live_base_sha, previous, "child-rebased", parent)
    _require(
        inherited_status == "diverged",
        f"PR #{number} head {head_sha} shares commit {inherited} with merged parent #{parent['number']}, but GitHub "
        f"cannot place {inherited} on either side of {base_ref}; history is ambiguous. Rebase only the child commits "
        f"onto {base_ref} and retry",
    )
    raise ValueError(
        f"PR #{number} was retargeted from working branch {previous!r} to {base_ref!r}, but head {head_sha} still "
        f"contains commit {inherited} from squash-merged parent #{parent['number']} (original head {parent['head']}). "
        f"The squash replaced that history, so this is an unrebased intermediate. Replay only the child commits onto "
        f"{base_ref} (bin/fm-pr-rebase-child.py), push the result on a fresh working ref or open a replacement PR, "
        f"and retry; do not land it."
    )
