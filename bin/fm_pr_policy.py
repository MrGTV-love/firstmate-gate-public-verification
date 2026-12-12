#!/usr/bin/env python3
"""Trusted destination protection and human-approval verification.

Only ``bin/fm-pr-merge.sh`` calls this module, through ``bin/fm_pr_gate.py``.
It is read-only: it never provisions, mutates or merges anything.  Every
refusal raises ``ValueError`` with the fact that failed and the concrete remedy.

Call contract::

    verify_policy(api, pr, changed_at, config_dir, *, inspector)

Both readers are callable with ``reader(path, *, paginate=False,
allow_404=False)``.  They read a repository-relative endpoint
(``pulls/9/files``), a global endpoint with a leading slash (``/user``), or the
repository itself (``''``).  ``paginate=True`` returns the flattened list of an
array endpoint.  ``allow_404=True`` returns ``None`` only for an actual 404.

``api`` is the ordinary authenticated merge reader.  It supplies the candidate,
principal, collaborator, diff, CODEOWNERS, review and submission facts, and one
side of the ruleset cross-check.  ``inspector`` is the trusted operator-owned
owner profile: it supplies only ``/user``, the pinned repository, the branch and
classic-protection reads, and the other ruleset side.  Neither reader is used
for a fact the other owns.  ``pr`` is the REST pull object.  ``changed_at`` is
the ISO UTC time of the latest base retarget, or ``''`` when the PR was never
retargeted.  ``config_dir`` is the home config directory holding
``fm_pr_policy.json``.

The policy is intentionally absolute:

* the destination must be exactly ``main`` or a nonempty case-sensitive
  ``integration/<name>`` branch; every other ref is a working ref;
* every applicable *active* ruleset must expose an explicitly empty bypass
  list to the trusted inspector, the merge principal must never bypass, and
  classic protection (read by the inspector) must enforce for administrators;
* the authenticated merge principal must match the configured non-admin
  identity;
* required pull-request, code-owner, stale-review, deletion,
  non-fast-forward and app-bound ``PR Gate`` rules must be effective.  For
  integration destinations, creation protection and either up-to-date checks
  or a merge queue are also required;
* protected changes are the trusted dependency paths (``.github/**``,
  ``ci/**``, ``bin/fm-*``, ``bin/fm_*`` and any configured additions) read
  from the complete paginated diff, including old and new rename names and
  deletions.  Ownership comes from the destination base's
  ``.github/CODEOWNERS``; a broad CODEOWNERS pattern does not expand the
  protected set to unrelated files;
* protected changes need a current explicit approval from a configured human
  who owns every protected path, at the current head and after the latest
  retarget.  The author and automation never count.
"""

from __future__ import annotations

import base64
import binascii
import json
import os
import re
import stat
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple
from urllib.parse import quote

__all__ = [
    "ACTIONS_APP_ID",
    "POLICY_FILENAME",
    "PR_GATE_CONTEXT",
    "TRUSTED_PROTECTED_PATTERNS",
    "verify_policy",
]

POLICY_FILENAME = "fm_pr_policy.json"
ACTIONS_APP_ID = 15368
PR_GATE_CONTEXT = "PR Gate"

# Paths whose change can alter this gate, its producer, its evidence or the
# ownership controls themselves.  Patterns use GitHub-style ``*`` (not across
# ``/``) and ``**`` (across ``/``).  The prefixes cover indirect dependencies
# (shared helpers, contracts and tests) without protecting unrelated paths.
TRUSTED_PROTECTED_PATTERNS: Tuple[str, ...] = (
    ".github/**",
    "ci/**",
    "bin/fm-*",
    "bin/fm_*",
)

_STATUS_VALUES = {"added", "removed", "modified", "renamed", "copied", "changed", "unchanged"}
_REVIEW_STATES = {"APPROVED", "CHANGES_REQUESTED", "COMMENTED", "DISMISSED", "PENDING"}
_SHA = re.compile(r"^[0-9a-fA-F]{40}$")
_LOGIN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*$")
_BOT_LOGIN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*\[bot\]$")


@dataclass(frozen=True)
class Identity:
    login: str
    id: int


@dataclass(frozen=True)
class PolicyConfig:
    repository_id: int
    repository_full_name: str
    merge_principal: Identity
    human_approvers: Tuple[Identity, ...]
    extra_protected_patterns: Tuple[str, ...]

    def human_for(self, login: str, user_id: int) -> Optional[Identity]:
        lowered = login.lower()
        for human in self.human_approvers:
            if human.login.lower() == lowered and human.id == user_id:
                return human
        return None


@dataclass(frozen=True)
class Facts:
    pull_request: bool = False
    code_owner: bool = False
    stale_reviews: bool = False
    pr_gate: bool = False
    deletion: bool = False
    non_fast_forward: bool = False
    creation: bool = False
    strict: bool = False
    queue: bool = False


@dataclass(frozen=True)
class PathChange:
    filename: str
    previous_filename: Optional[str]
    status: str

    def paths(self) -> Tuple[str, ...]:
        if self.status == "renamed" and self.previous_filename:
            return (self.previous_filename, self.filename)
        return (self.filename,)


def _need(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def _positive_int(value: Any, label: str) -> int:
    _need(type(value) is int and value > 0, f"{label} is missing or not a positive integer")
    return value


def _sha(value: Any, label: str) -> str:
    _need(isinstance(value, str) and bool(_SHA.fullmatch(value)), f"{label} is not a 40-character Git SHA")
    return value.lower()


def _parse_iso(value: Any, label: str) -> datetime:
    _need(isinstance(value, str) and value != "", f"{label} is missing or empty")
    text = value[:-1] + "+00:00" if value.endswith("Z") else value
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError as exc:
        raise ValueError(f"{label} is not an ISO-8601 timestamp ({exc})") from exc
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc)


def _dot_path(value: Any, label: str) -> str:
    _need(isinstance(value, str) and value != "", f"{label} is missing")
    _need(
        "\x00" not in value and "\\" not in value and not any(ord(char) < 32 or ord(char) == 127 for char in value),
        f"{label} {value!r} is not a repository-relative path",
    )
    _need(not value.startswith("/"), f"{label} {value!r} is absolute")
    parts = value.split("/")
    _need(all(part not in ("", ".", "..") for part in parts), f"{label} {value!r} escapes its repository path")
    return value


def _glob_regex(pattern: str) -> str:
    """Translate a GitHub-style ref/path glob to an anchored regular expression.

    ``*`` and ``?`` never cross ``/``; ``**`` does, and ``**/`` also matches
    zero path segments so a recursive pattern covers both direct and nested
    names.
    """

    out = ["^"]
    i = 0
    while i < len(pattern):
        char = pattern[i]
        if char == "*":
            if i + 1 < len(pattern) and pattern[i + 1] == "*":
                i += 2
                if i < len(pattern) and pattern[i] == "/":
                    out.append("(?:.*/)?")
                    i += 1
                else:
                    out.append(".*")
            else:
                out.append("[^/]*")
                i += 1
        elif char == "?":
            out.append("[^/]")
            i += 1
        elif char == "[":
            end = pattern.find("]", i + 1)
            if end < 0:
                raise ValueError(f"invalid glob pattern {pattern!r}: unclosed character class")
            body = pattern[i + 1 : end]
            _need(body != "", f"invalid glob pattern {pattern!r}: empty character class")
            if body.startswith("!"):
                body = "^" + body[1:]
            out.append("[" + body + "]")
            i = end + 1
        else:
            out.append(re.escape(char))
            i += 1
    out.append("$")
    return "".join(out)


def _glob_match(pattern: str, value: str) -> bool:
    try:
        return re.fullmatch(_glob_regex(pattern), value) is not None
    except re.error as exc:
        raise ValueError(f"invalid glob pattern {pattern!r}: {exc}") from exc


def _ref_match(pattern: str, ref: str, default_branch: str) -> bool:
    _need(isinstance(pattern, str) and pattern != "", "a ruleset has an empty ref pattern")
    if pattern == "~ALL":
        return True
    if pattern == "~DEFAULT_BRANCH":
        pattern = f"refs/heads/{default_branch}"
    elif pattern.startswith("~"):
        raise ValueError(f"ruleset uses unsupported ref pattern {pattern!r}; refusing to guess its scope")
    return _glob_match(pattern, ref)


def load_policy_config(config_dir: Any) -> PolicyConfig:
    """Read and strictly validate ``<config_dir>/fm_pr_policy.json``."""

    _need(isinstance(config_dir, (str, Path)), "policy config directory is missing")
    root = Path(config_dir)
    _need(root.is_dir() and not root.is_symlink(),
          f"policy config directory {root} is missing or is not a real directory; create it with the merge operator's ownership")
    try:
        dir_info = root.stat()
    except OSError as exc:
        raise ValueError(f"policy config directory {root} cannot be read: {exc}") from exc
    _need(stat.S_ISDIR(dir_info.st_mode), f"policy config directory {root} is not a directory")
    _need(dir_info.st_uid == os.getuid(),
          f"policy config directory {root} is not owned by the merge operator")
    _need(not dir_info.st_mode & (stat.S_IWGRP | stat.S_IWOTH),
          f"policy config directory {root} is writable by group or others; restrict it to the merge operator")
    path = root / POLICY_FILENAME
    _need(path.exists(), f"merge policy config {path} is missing; create it with the repository, dedicated merge principal and authorized human reviewers before landing")
    _need(not path.is_symlink(), f"merge policy config {path} must be a regular file, not a symlink")
    try:
        info = path.stat()
    except OSError as exc:
        raise ValueError(f"merge policy config {path} cannot be read: {exc}") from exc
    _need(stat.S_ISREG(info.st_mode), f"merge policy config {path} is not a regular file")
    _need(info.st_uid == os.getuid(), f"merge policy config {path} is not owned by the merge operator")
    _need(not info.st_mode & (stat.S_IWGRP | stat.S_IWOTH), f"merge policy config {path} is writable by group or others; restrict it to the merge operator")

    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValueError(f"merge policy config {path} is unreadable: {exc}") from exc
    _need(isinstance(data, dict), f"merge policy config {path} must contain one JSON object")
    allowed = {"repository", "merge_principal", "human_approvers", "protected_paths"}
    extra = sorted(set(data) - allowed)
    _need(not extra, f"merge policy config {path} has unknown keys {', '.join(extra)}; allowed keys are {', '.join(sorted(allowed))}")

    repository = data.get("repository")
    _need(isinstance(repository, dict), f"merge policy config {path} needs a 'repository' object")
    repository_id = _positive_int(repository.get("id"), "policy repository id")
    full_name = repository.get("full_name")
    _need(isinstance(full_name, str) and full_name.count("/") == 1 and all(full_name.split("/")),
          f"merge policy config {path} repository.full_name must be 'owner/name'")
    parts = full_name.split("/")
    _need(all(part.strip() == part and part for part in parts), f"merge policy config {path} repository.full_name is malformed")

    principal = _config_identity(data.get("merge_principal"), "merge_principal", path)
    _need(not principal.login.lower().endswith("[bot]"),
          f"merge policy config {path} merge_principal must be a user identity, not automation")
    humans_raw = data.get("human_approvers")
    _need(isinstance(humans_raw, list) and humans_raw, f"merge policy config {path} needs a nonempty 'human_approvers' list")
    humans: List[Identity] = []
    seen_logins: Dict[str, int] = {}
    seen_ids: Dict[int, str] = {}
    for index, raw in enumerate(humans_raw):
        human = _config_identity(raw, f"human_approvers[{index}]", path)
        lowered = human.login.lower()
        _need(not lowered.endswith("[bot]"), f"merge policy config {path} human reviewer {human.login!r} is automation")
        _need(lowered not in seen_logins, f"merge policy config {path} lists human reviewer {human.login!r} more than once")
        _need(human.id not in seen_ids, f"merge policy config {path} lists human id {human.id} more than once")
        _need(lowered != principal.login.lower() and human.id != principal.id,
              f"merge policy config {path} must not authorize the merge principal as a human reviewer")
        seen_logins[lowered] = human.id
        seen_ids[human.id] = human.login
        humans.append(human)

    patterns_raw = data.get("protected_paths", [])
    _need(isinstance(patterns_raw, list), f"merge policy config {path} protected_paths must be a list")
    patterns: List[str] = []
    for item in patterns_raw:
        _need(isinstance(item, str) and item and not item.startswith("/") and ".." not in item.split("/"),
              f"merge policy config {path} protected_paths entry {item!r} must be a nonempty relative glob")
        patterns.append(item)

    return PolicyConfig(
        repository_id=repository_id,
        repository_full_name=full_name,
        merge_principal=principal,
        human_approvers=tuple(humans),
        extra_protected_patterns=tuple(patterns),
    )


def _config_identity(raw: Any, label: str, path: Path) -> Identity:
    _need(isinstance(raw, dict), f"merge policy config {path} {label} must be an object")
    login = raw.get("login")
    user_id = raw.get("id")
    _need(
        isinstance(login, str) and bool(_LOGIN.fullmatch(login) or _BOT_LOGIN.fullmatch(login)),
        f"merge policy config {path} {label}.login is missing or not a GitHub login",
    )
    _need(type(user_id) is int and user_id > 0, f"merge policy config {path} {label}.id must be a positive integer")
    return Identity(login=login, id=user_id)


def _identity_from_user(raw: Any, label: str) -> Dict[str, Any]:
    _need(isinstance(raw, dict), f"{label} is missing or unreadable")
    login = raw.get("login")
    user_id = raw.get("id")
    user_type = raw.get("type")
    _need(isinstance(login, str) and login, f"{label} has no login")
    _need(type(user_id) is int and user_id > 0, f"{label} has no numeric id")
    _need(isinstance(user_type, str) and user_type, f"{label} has no account type")
    return {"login": login, "id": user_id, "type": user_type}


def _same_identity(raw: Dict[str, Any], expected: Identity) -> bool:
    return raw["login"].lower() == expected.login.lower() and raw["id"] == expected.id


def _pinned_owner(repo: Dict[str, Any]) -> Identity:
    owner = repo.get("owner")
    _need(isinstance(owner, dict), "repository owner is unreadable; cannot pin the trusted inspector identity")
    login = owner.get("login")
    user_id = owner.get("id")
    user_type = owner.get("type")
    _need(isinstance(login, str) and bool(_LOGIN.fullmatch(login)),
          "repository owner login is missing or not a GitHub login")
    _need(type(user_id) is int and user_id > 0, "repository owner numeric id is missing")
    _need(isinstance(user_type, str) and user_type, "repository owner account type is missing")
    _need(user_type == "User",
          f"repository owner {login} is a {user_type} account, not a personal user; "
          "the trusted inspector must be pinned to a personal repository owner")
    return Identity(login=login, id=user_id)


def _inspector_repository(
    inspector: Any, config: PolicyConfig, repo: Dict[str, Any], owner: Identity
) -> None:
    """Prove the trusted inspector sees the pinned repository as its owner."""

    inspector_repo = _repo(inspector, config)
    _need(
        inspector_repo.get("id") == repo.get("id")
        and isinstance(inspector_repo.get("full_name"), str)
        and inspector_repo["full_name"].lower() == repo["full_name"].lower(),
        "the trusted inspector resolves a different repository than the merge principal; "
        "restore the pinned inspector profile before landing",
    )
    inspector_owner = _pinned_owner(inspector_repo)
    _need(
        _same_identity({"login": inspector_owner.login, "id": inspector_owner.id}, owner),
        f"trusted inspector repository owner {inspector_owner.login} (id {inspector_owner.id}) is not the "
        f"pinned owner {owner.login} (id {owner.id}); restore the inspector profile",
    )
    user = _identity_from_user(inspector("/user"), "trusted policy inspector")
    _need(user["type"] == "User",
          f"trusted policy inspector {user['login']} is a {user['type']} identity, not a user")
    _need(
        _same_identity(user, owner),
        f"trusted policy inspector {user['login']} (id {user['id']}) is not the pinned repository owner "
        f"{owner.login} (id {owner.id}); run the inspector profile with the repository owner's credentials",
    )


def _destination(pr: Dict[str, Any]) -> Tuple[str, str]:
    base = pr.get("base")
    _need(isinstance(base, dict), "pull request has no readable base branch")
    target = base.get("ref")
    _need(isinstance(target, str) and target, "pull request base ref is missing")
    if target == "main":
        return target, "main"
    prefix = "integration/"
    if target.startswith(prefix):
        remainder = target[len(prefix):]
        _need(bool(remainder), f"destination {target!r} is not a nonempty integration branch; Firstmate can land only 'main' or 'integration/<name>'")
        _need(not any(char in target for char in "*?[]\\ \t\r\n\x00"),
              f"destination {target!r} contains a wildcard or whitespace; Firstmate can land only an exact branch name")
        _need(not target.endswith("/") and "//" not in remainder,
              f"destination {target!r} is not a valid integration branch name")
        _need(all(part not in ("", ".", "..") for part in remainder.split("/")),
              f"destination {target!r} is not a valid integration branch name")
        return target, "integration"
    raise ValueError(
        f"destination {target!r} is a working ref; Firstmate can land only 'main' or a nonempty case-sensitive 'integration/<name>' branch. "
        "Retarget the PR to a protected destination or keep it as a reviewed working branch that never lands through Firstmate."
    )


def _repo(api: Any, config: PolicyConfig) -> Dict[str, Any]:
    repo = api("")
    _need(isinstance(repo, dict), "GitHub did not return a readable repository object")
    _need(repo.get("id") == config.repository_id,
          f"policy config pins repository id {config.repository_id} but GitHub resolved {repo.get('id')!r}; correct {POLICY_FILENAME}")
    full_name = repo.get("full_name")
    _need(isinstance(full_name, str) and full_name.lower() == config.repository_full_name.lower(),
          f"policy config pins repository {config.repository_full_name!r} but GitHub resolved {full_name!r}")
    _need(isinstance(repo.get("default_branch"), str) and repo["default_branch"],
          "repository default branch is unreadable; cannot resolve ~DEFAULT_BRANCH")
    permissions = repo.get("permissions")
    _need(isinstance(permissions, dict), "repository permissions for the authenticated merge principal are unreadable")
    _need(isinstance(permissions.get("admin"), bool),
          "repository permissions for the authenticated merge principal do not report the admin flag; refusing to infer a non-admin identity")
    return repo


def _principal(api: Any, config: PolicyConfig, repo: Dict[str, Any]) -> Dict[str, Any]:
    user = _identity_from_user(api("/user"), "authenticated merge principal")
    _need(_same_identity(user, config.merge_principal),
          f"authenticated principal {user['login']} (id {user['id']}) is not the configured merge principal "
          f"{config.merge_principal.login} (id {config.merge_principal.id}); run the merge with the dedicated merge identity")
    _need(user["type"] == "User", f"merge principal {user['login']} is a {user['type']} identity, not a user")
    permissions = repo["permissions"]
    _need(permissions.get("admin") is False,
          f"merge principal {user['login']} has repository administration rights; use a dedicated non-admin principal without rule-management rights")
    _need(permissions.get("push") is True,
          f"merge principal {user['login']} does not report the repository write (push) permission; "
          "use a dedicated non-admin principal with an actual write role")
    permission = api(f"collaborators/{quote(user['login'], safe='')}/permission")
    _need(isinstance(permission, dict), "merge principal repository permission is unreadable")
    level = permission.get("permission")
    _need(isinstance(level, str) and level, "merge principal repository permission has no permission level")
    _need(level != "admin", f"merge principal {user['login']} resolves to repository admin; use a dedicated non-admin principal")
    role_name = permission.get("role_name")
    _need(role_name is None or (isinstance(role_name, str) and role_name != "admin"),
          f"merge principal {user['login']} resolves to the admin role; use a dedicated non-admin principal")
    _need(level == "write",
          f"merge principal {user['login']} resolves to the {level!r} repository role, not the write role; "
          "use a dedicated non-admin principal with an actual write role")
    _need(role_name is None or role_name == "write",
          f"merge principal {user['login']} resolves to the {role_name!r} role, not the write role; "
          "use a dedicated non-admin principal with an actual write role")
    return user


def _matches_builtin(path: str, extra: Sequence[str]) -> bool:
    lowered = path.lower()
    for pattern in tuple(TRUSTED_PROTECTED_PATTERNS) + tuple(extra):
        if _glob_match(pattern.lower(), lowered):
            return True
    return False


def _has_full_ruleset(summary: Dict[str, Any]) -> bool:
    return "rules" in summary and "conditions" in summary and "bypass_actors" in summary


def _ruleset_applies(detail: Dict[str, Any], ref: str, default_branch: str) -> bool:
    conditions = detail.get("conditions")
    _need(isinstance(conditions, dict), f"ruleset {detail.get('id')} conditions are unreadable")
    ref_name = conditions.get("ref_name")
    _need(isinstance(ref_name, dict), f"ruleset {detail.get('id')} has no readable ref-name condition")
    include = ref_name.get("include")
    exclude = ref_name.get("exclude", [])
    _need(isinstance(include, list) and include, f"ruleset {detail.get('id')} has an empty or unreadable include list")
    _need(isinstance(exclude, list), f"ruleset {detail.get('id')} has an unreadable exclude list")
    _need(all(isinstance(item, str) for item in include + exclude), f"ruleset {detail.get('id')} has a non-string ref pattern")
    if not any(_ref_match(pattern, ref, default_branch) for pattern in include):
        return False
    return not any(_ref_match(pattern, ref, default_branch) for pattern in exclude)


def _describe_bypass(bypass: Sequence[Any]) -> str:
    described = []
    for actor in bypass:
        if isinstance(actor, dict):
            described.append(
                f"{actor.get('actor_type') or 'unknown'}:{actor.get('actor_id')}"
                f"({actor.get('bypass_mode') or 'always'})"
            )
        else:
            described.append(repr(actor))
    return ", ".join(described)


def _check_inspector_bypass(detail: Dict[str, Any]) -> None:
    """The inspector must report an explicitly empty bypass list."""

    rid = detail.get("id")
    name = detail.get("name")
    if "bypass_actors" not in detail or detail.get("bypass_actors") is None:
        raise ValueError(
            f"trusted inspector view of active ruleset {rid} ({name}) does not expose its bypass actors; "
            "the owner inspector must report an explicitly empty list before landing"
        )
    bypass = detail["bypass_actors"]
    _need(isinstance(bypass, list), f"inspector view of ruleset {rid} bypass_actors is not a list")
    if bypass:
        raise ValueError(
            f"inspector view of active ruleset {rid} ({name}) grants bypass actors {_describe_bypass(bypass)}; "
            "remove every bypass actor so the non-admin merge principal is subject to the same rules"
        )


def _check_merger_bypass(detail: Dict[str, Any]) -> None:
    """The merger may see a hidden list but must never be able to bypass."""

    rid = detail.get("id")
    name = detail.get("name")
    bypass = detail.get("bypass_actors")
    if bypass is not None:
        _need(isinstance(bypass, list), f"ruleset {rid} bypass_actors is not a list")
        if bypass:
            raise ValueError(
                f"active ruleset {rid} ({name}) grants bypass actors {_describe_bypass(bypass)}; "
                "remove every bypass actor so the non-admin merge principal is subject to the same rules"
            )
    can_bypass = detail.get("current_user_can_bypass")
    _need(
        can_bypass == "never",
        f"active ruleset {rid} ({name}) reports the merge principal can bypass ({can_bypass!r}) or does not report it; "
        "require an explicit 'never' and remove every bypass grant",
    )


RELEVANT_RULESET_FIELDS: Tuple[str, ...] = ("id", "name", "target", "enforcement", "conditions", "rules")


def _relevant_ruleset(detail: Dict[str, Any]) -> Dict[str, Any]:
    """Return the policy-relevant fields both readers must agree on.

    ``bypass_actors`` may legitimately be hidden from the merger, and
    ``current_user_can_bypass`` is viewer-specific, so neither is compared.
    """

    return {key: detail.get(key) for key in RELEVANT_RULESET_FIELDS}


def _merge_ruleset_facts(facts: Facts, detail: Dict[str, Any]) -> Facts:
    rid = detail.get("id")
    rules = detail.get("rules")
    _need(isinstance(rules, list) and rules, f"active applicable ruleset {rid} has no readable rules")
    pull_request = facts.pull_request
    code_owner = facts.code_owner
    stale = facts.stale_reviews
    pr_gate = facts.pr_gate
    deletion = facts.deletion
    non_fast_forward = facts.non_fast_forward
    creation = facts.creation
    strict = facts.strict
    queue = facts.queue
    for rule in rules:
        _need(isinstance(rule, dict), f"ruleset {rid} contains an unreadable rule")
        rule_type = rule.get("type")
        _need(isinstance(rule_type, str) and rule_type, f"ruleset {rid} contains a rule without a type")
        if rule_type == "deletion":
            deletion = True
        elif rule_type == "non_fast_forward":
            non_fast_forward = True
        elif rule_type == "creation":
            creation = True
        elif rule_type == "pull_request":
            params = rule.get("parameters")
            _need(isinstance(params, dict), f"ruleset {rid} pull_request rule has no readable parameters")
            _need(isinstance(params.get("require_code_owner_review"), bool),
                  f"ruleset {rid} pull_request rule does not report require_code_owner_review")
            _need(isinstance(params.get("dismiss_stale_reviews_on_push"), bool),
                  f"ruleset {rid} pull_request rule does not report dismiss_stale_reviews_on_push")
            pull_request = True
            code_owner = code_owner or params["require_code_owner_review"] is True
            stale = stale or params["dismiss_stale_reviews_on_push"] is True
        elif rule_type == "required_status_checks":
            params = rule.get("parameters")
            _need(isinstance(params, dict), f"ruleset {rid} required_status_checks rule has no readable parameters")
            strict_value = params.get("strict_required_status_checks_policy")
            _need(isinstance(strict_value, bool),
                  f"ruleset {rid} required_status_checks rule does not report strict_required_status_checks_policy")
            strict = strict or strict_value
            checks = params.get("required_status_checks")
            _need(isinstance(checks, list) and checks,
                  f"ruleset {rid} required_status_checks rule has no readable required checks")
            for check in checks:
                _need(isinstance(check, dict), f"ruleset {rid} contains an unreadable required status check")
                context = check.get("context")
                _need(isinstance(context, str) and context,
                      f"ruleset {rid} required status check has no context")
                if context == PR_GATE_CONTEXT and check.get("integration_id") == ACTIONS_APP_ID:
                    pr_gate = True
        elif rule_type == "merge_queue":
            _need(isinstance(rule.get("parameters"), dict), f"ruleset {rid} merge_queue rule has no readable parameters")
            queue = True
    return Facts(
        pull_request=pull_request,
        code_owner=code_owner,
        stale_reviews=stale,
        pr_gate=pr_gate,
        deletion=deletion,
        non_fast_forward=non_fast_forward,
        creation=creation,
        strict=strict,
        queue=queue,
    )


def _classic_protection(api: Any, target: str, facts: Facts) -> Tuple[bool, Facts]:
    quoted = quote(target, safe="")
    branch = api(f"branches/{quoted}")
    _need(isinstance(branch, dict), f"branch {target!r} is not readable")
    protected = branch.get("protected")
    _need(isinstance(protected, bool), f"branch {target!r} does not report whether it is protected")
    if not protected:
        return False, facts

    # The branch summary does not carry enforce_admins or the deletion/history
    # switches.  Read the protection endpoint, which does.  When it 404s, the
    # summary must prove no classic protection is enabled; otherwise the two
    # GitHub shapes disagree and the policy refuses rather than guessing.
    detail = api(f"branches/{quoted}/protection", allow_404=True)
    if detail is None:
        summary = branch.get("protection")
        _need(isinstance(summary, dict),
              f"branch {target!r} reports protection but neither classic protection details nor a summary are readable; "
              "grant the merge principal read access or remove classic protection")
        enabled = summary.get("enabled")
        _need(isinstance(enabled, bool),
              f"branch {target!r} protection summary does not report whether classic protection is enabled; refusing ambiguity")
        if enabled is False:
            return False, facts
        raise ValueError(
            f"branch {target!r} reports classic protection enabled but its protection details returned 404; "
            "the merge principal cannot verify enforce_admins or deletion/history settings. "
            "Grant read access to classic branch protection or remove classic protection before landing"
        )

    _need(isinstance(detail, dict), f"branch {target!r} classic protection details are unreadable")
    enforce = detail.get("enforce_admins")
    _need(isinstance(enforce, dict) and isinstance(enforce.get("enabled"), bool),
          f"branch {target!r} classic protection does not report enforce_admins")
    _need(enforce["enabled"] is True,
          f"branch {target!r} classic protection does not enforce for administrators; enable enforce_admins or remove classic protection")

    pull_request = facts.pull_request
    code_owner = facts.code_owner
    stale = facts.stale_reviews
    pr_gate = facts.pr_gate
    strict = facts.strict
    deletion = facts.deletion
    non_fast_forward = facts.non_fast_forward
    creation = facts.creation

    reviews = detail.get("required_pull_request_reviews")
    if reviews is not None:
        _need(isinstance(reviews, dict), f"branch {target!r} classic required_pull_request_reviews is unreadable")
        _need(isinstance(reviews.get("require_code_owner_reviews"), bool),
              f"branch {target!r} classic protection does not report require_code_owner_reviews")
        _need(isinstance(reviews.get("dismiss_stale_reviews"), bool),
              f"branch {target!r} classic protection does not report dismiss_stale_reviews")
        pull_request = True
        code_owner = code_owner or reviews["require_code_owner_reviews"] is True
        stale = stale or reviews["dismiss_stale_reviews"] is True
        allowances = reviews.get("bypass_pull_request_allowances")
        if allowances is not None:
            _need(isinstance(allowances, dict),
                  f"branch {target!r} classic bypass_pull_request_allowances is unreadable")
            for kind in ("users", "teams", "apps"):
                value = allowances.get(kind, [])
                _need(isinstance(value, list),
                      f"branch {target!r} classic bypass_pull_request_allowances.{kind} is unreadable")
                _need(not value,
                      f"branch {target!r} classic protection grants bypass pull-request allowances for {kind}; "
                      "remove them so approval and required checks cannot be bypassed")

    checks = detail.get("required_status_checks")
    if checks is not None:
        _need(isinstance(checks, dict), f"branch {target!r} classic required_status_checks is unreadable")
        _need(isinstance(checks.get("strict"), bool),
              f"branch {target!r} classic required_status_checks does not report strict")
        strict = strict or checks["strict"] is True
        listed = checks.get("checks")
        _need(isinstance(listed, list), f"branch {target!r} classic required_status_checks has no readable checks")
        for check in listed:
            _need(isinstance(check, dict), f"branch {target!r} contains an unreadable classic required check")
            context = check.get("context")
            _need(isinstance(context, str) and context,
                  f"branch {target!r} classic required status check has no context")
            if context == PR_GATE_CONTEXT and check.get("app_id") == ACTIONS_APP_ID:
                pr_gate = True

    allow_deletions = detail.get("allow_deletions")
    _need(isinstance(allow_deletions, dict) and isinstance(allow_deletions.get("enabled"), bool),
          f"branch {target!r} classic protection does not report allow_deletions")
    deletion = deletion or allow_deletions["enabled"] is False

    allow_force = detail.get("allow_force_pushes")
    _need(isinstance(allow_force, dict) and isinstance(allow_force.get("enabled"), bool),
          f"branch {target!r} classic protection does not report allow_force_pushes")
    non_fast_forward = non_fast_forward or allow_force["enabled"] is False

    block_creations = detail.get("block_creations")
    if block_creations is not None:
        _need(isinstance(block_creations, dict) and isinstance(block_creations.get("enabled"), bool),
              f"branch {target!r} classic protection does not report block_creations")
        creation = creation or block_creations["enabled"] is True

    return True, Facts(
        pull_request=pull_request,
        code_owner=code_owner,
        stale_reviews=stale,
        pr_gate=pr_gate,
        deletion=deletion,
        non_fast_forward=non_fast_forward,
        creation=creation,
        strict=strict,
        queue=facts.queue,
    )


def _require_facts(facts: Facts, kind: str, target: str, ruleset_file: str) -> None:
    missing: List[str] = []
    if not facts.pull_request:
        missing.append("an active pull-request requirement")
    if not facts.code_owner:
        missing.append("required code-owner review")
    if not facts.stale_reviews:
        missing.append("dismissal of stale reviews on push")
    if not facts.pr_gate:
        missing.append(f"the app-bound {PR_GATE_CONTEXT!r} status check from GitHub Actions (app {ACTIONS_APP_ID})")
    if not facts.deletion:
        missing.append("deletion protection")
    if not facts.non_fast_forward:
        missing.append("non-fast-forward protection")
    if kind == "integration":
        if not facts.creation:
            missing.append("integration creation protection")
        if not (facts.strict or facts.queue):
            missing.append("up-to-date status checks or a verified merge queue")
    if missing:
        raise ValueError(
            f"destination {target!r} is missing {', '.join(missing)}; provision the static ruleset "
            f".github/rulesets/{ruleset_file} and keep every existing stricter requirement"
        )


def _ruleset_inventory(api: Any) -> Dict[int, Dict[str, Any]]:
    """Read every branch ruleset detail, keyed by numeric ruleset id."""

    summaries = api("rulesets?targets=branch&per_page=100", paginate=True)
    _need(isinstance(summaries, list), "repository rulesets are unreadable")
    details: Dict[int, Dict[str, Any]] = {}
    for summary in summaries:
        _need(isinstance(summary, dict), "repository rulesets contain an unreadable entry")
        rid = _positive_int(summary.get("id"), "repository ruleset id")
        _need(rid not in details, f"rulesets changed while they were paginated: duplicate ruleset {rid}; retry")
        if summary.get("target") not in (None, "branch"):
            continue
        detail = summary
        if not _has_full_ruleset(summary):
            detail = api(f"rulesets/{rid}")
            _need(isinstance(detail, dict), f"ruleset {rid} is unreadable")
            _need(detail.get("id") == rid, f"GitHub returned ruleset {detail.get('id')!r} while reading {rid}")
        detail_target = detail.get("target")
        _need(isinstance(detail_target, str), f"ruleset {rid} does not report a target")
        if detail_target != "branch":
            continue
        details[rid] = detail
    return details


def _effective_protection(
    api: Any, inspector: Any, target: str, repo: Dict[str, Any], kind: str
) -> Tuple[Facts, List[int], bool]:
    merger_rulesets = _ruleset_inventory(api)
    inspector_rulesets = _ruleset_inventory(inspector)
    missing_from_merger = sorted(set(inspector_rulesets) - set(merger_rulesets))
    missing_from_inspector = sorted(set(merger_rulesets) - set(inspector_rulesets))
    _need(
        not missing_from_merger and not missing_from_inspector,
        "branch ruleset inventory differs between the merge principal and the trusted inspector "
        f"(merger missing {missing_from_merger or 'none'}, inspector missing {missing_from_inspector or 'none'}); "
        "refuse hidden, partial or stale evidence and restore both readers",
    )

    facts = Facts()
    applied: List[int] = []
    default_branch = repo["default_branch"]
    ref = f"refs/heads/{target}"
    for rid in sorted(merger_rulesets):
        detail = merger_rulesets[rid]
        trusted = inspector_rulesets[rid]
        _need(
            _relevant_ruleset(detail) == _relevant_ruleset(trusted),
            f"ruleset {rid} detail differs between the merge principal and the trusted inspector; "
            "refuse hidden, partial or stale evidence and restore both readers",
        )
        enforcement = detail.get("enforcement")
        _need(isinstance(enforcement, str), f"ruleset {rid} does not report an enforcement state")
        if enforcement != "active":
            continue
        if not _ruleset_applies(detail, ref, default_branch):
            continue
        _check_inspector_bypass(trusted)
        _check_merger_bypass(detail)
        facts = _merge_ruleset_facts(facts, detail)
        applied.append(rid)

    classic, facts = _classic_protection(inspector, target, facts)
    if not applied and not classic:
        raise ValueError(
            f"destination {target!r} has no active applicable ruleset and no enabled classic protection; "
            f"provision .github/rulesets/{'integration' if kind == 'integration' else 'main'}.json before landing"
        )
    _require_facts(facts, kind, target, "integration.json" if kind == "integration" else "main.json")
    return facts, applied, classic


def _read_changed_files(api: Any, number: int, pr: Dict[str, Any]) -> List[PathChange]:
    total = pr.get("changed_files")
    _need(type(total) is int and total >= 0, "pull request changed_files count is missing or invalid")
    files = api(f"pulls/{number}/files?per_page=100", paginate=True)
    _need(isinstance(files, list), "pull request files are unreadable")
    _need(
        len(files) == total,
        f"incomplete diff coverage: the pull request reports {total} changed files but GitHub returned {len(files)}; "
        "retry only with a complete paginated diff",
    )
    entries: List[PathChange] = []
    seen = set()
    for item in files:
        _need(isinstance(item, dict), "pull request files contain an unreadable entry")
        filename = _dot_path(item.get("filename"), "changed file name")
        status = item.get("status")
        _need(isinstance(status, str) and status in _STATUS_VALUES,
              f"changed file {filename!r} has an unreadable status {status!r}")
        previous: Optional[str] = None
        if status in ("renamed", "copied"):
            previous = _dot_path(item.get("previous_filename"), f"previous name for {filename!r}")
        elif item.get("previous_filename") is not None:
            _dot_path(item["previous_filename"], f"previous name for {filename!r}")
        _need(filename not in seen, f"diff changed while it was paginated: duplicate changed file {filename!r}; retry")
        seen.add(filename)
        entries.append(PathChange(filename=filename, previous_filename=previous, status=status))
    return entries


def _read_codeowners(api: Any, base_sha: str) -> str:
    path = f"contents/.github/CODEOWNERS?ref={quote(base_sha, safe='')}"
    data = api(path, allow_404=True)
    if data is None:
        raise ValueError(
            "the destination base has no .github/CODEOWNERS; copy .github/rulesets/CODEOWNERS.example to "
            ".github/CODEOWNERS on the protected base and replace every @OWNER placeholder before relying on "
            "human approval. The change implementing this policy must be landed through that bootstrap, not around it"
        )
    _need(isinstance(data, dict), ".github/CODEOWNERS response is unreadable")
    _need(data.get("type") == "file", ".github/CODEOWNERS is not a regular file")
    _need(data.get("encoding") == "base64" and isinstance(data.get("content"), str),
          ".github/CODEOWNERS content is not base64-encoded; refusing incomplete ownership coverage")
    try:
        raw = base64.b64decode(data["content"])
    except (binascii.Error, ValueError) as exc:
        raise ValueError(f".github/CODEOWNERS content is not valid base64: {exc}") from exc
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise ValueError(f".github/CODEOWNERS is not valid UTF-8: {exc}") from exc
    _need(text.strip() != "", ".github/CODEOWNERS is empty; protected paths have no owner")
    return text


def _strip_comment(line: str) -> str:
    out = []
    escaped = False
    for char in line:
        if escaped:
            out.append(char)
            escaped = False
        elif char == "\\":
            out.append(char)
            escaped = True
        elif char == "#":
            break
        else:
            out.append(char)
    return "".join(out)


def _codeowners_tokens(line: str) -> List[str]:
    tokens: List[str] = []
    current: List[str] = []
    escaped = False
    for char in line:
        if escaped:
            current.append(char)
            escaped = False
        elif char == "\\":
            escaped = True
        elif char.isspace():
            if current:
                tokens.append("".join(current))
                current = []
        else:
            current.append(char)
    if escaped:
        raise ValueError("CODEOWNERS has a trailing escape")
    if current:
        tokens.append("".join(current))
    return tokens


def _parse_codeowners(text: str) -> List[Tuple[str, Tuple[str, ...]]]:
    patterns: List[Tuple[str, Tuple[str, ...]]] = []
    for line_number, raw in enumerate(text.splitlines(), 1):
        line = _strip_comment(raw).strip()
        if not line:
            continue
        tokens = _codeowners_tokens(line)
        if not tokens:
            continue
        pattern = tokens[0]
        _need(not pattern.startswith("!"),
              f"CODEOWNERS line {line_number} uses negation, which GitHub does not support; express the protected owner directly")
        _need(pattern and "\x00" not in pattern,
              f"CODEOWNERS line {line_number} has an unreadable pattern")
        owners: List[str] = []
        for token in tokens[1:]:
            if not token.startswith("@"):
                continue
            owner = token[1:]
            _need(bool(owner) and not any(char.isspace() for char in owner),
                  f"CODEOWNERS line {line_number} has an unreadable owner {token!r}")
            _need(owner.count("/") <= 1 and all(part for part in owner.split("/")),
                  f"CODEOWNERS line {line_number} has an unreadable team owner {token!r}")
            owners.append(owner)
        if owners:
            patterns.append((pattern, tuple(owners)))
    return patterns


def _codeowners_match(pattern: str, path: str) -> bool:
    candidate = pattern
    _need(not candidate.startswith("!"), f"CODEOWNERS negation {pattern!r} is unsupported")
    if candidate.startswith("/"):
        candidate = candidate[1:]
    if candidate.endswith("/"):
        candidate += "**"
    _need(bool(candidate), f"CODEOWNERS pattern {pattern!r} is empty")
    try:
        if "/" in candidate:
            return re.fullmatch(_glob_regex(candidate), path) is not None
        return re.search(r"(?:^|/)" + _glob_regex(candidate)[1:-1] + r"$", path) is not None
    except re.error as exc:
        raise ValueError(f"invalid CODEOWNERS pattern {pattern!r}: {exc}") from exc


def _codeowners_for(patterns: Sequence[Tuple[str, Tuple[str, ...]]], path: str) -> Optional[Tuple[str, ...]]:
    owners: Optional[Tuple[str, ...]] = None
    for pattern, candidates in patterns:
        if _codeowners_match(pattern, path):
            owners = candidates
    return owners


def _protected_paths(
    entries: Iterable[PathChange], patterns: Sequence[Tuple[str, Tuple[str, ...]]], config: PolicyConfig
) -> Dict[str, Tuple[str, ...]]:
    protected: Dict[str, Tuple[str, ...]] = {}
    for entry in entries:
        for path in entry.paths():
            if _matches_builtin(path, config.extra_protected_patterns):
                # CODEOWNERS supplies the owner of a dependency path; it never
                # turns an unrelated path into a protected change.
                protected[path] = _codeowners_for(patterns, path) or ()
    return protected


def _read_reviews(api: Any, number: int) -> List[Dict[str, Any]]:
    reviews = api(f"pulls/{number}/reviews?per_page=100", paginate=True)
    _need(isinstance(reviews, list), "pull request reviews are unreadable")
    parsed: List[Dict[str, Any]] = []
    seen = set()
    for review in reviews:
        _need(isinstance(review, dict), "pull request reviews contain an unreadable entry")
        review_id = _positive_int(review.get("id"), "review id")
        _need(review_id not in seen, f"reviews changed while paginated: duplicate review {review_id}; retry")
        seen.add(review_id)
        state = review.get("state")
        _need(isinstance(state, str) and state.upper() in _REVIEW_STATES,
              f"review {review_id} has an unreadable state {state!r}")
        state = state.upper()
        if state == "PENDING":
            continue
        user = _identity_from_user(review.get("user"), f"review {review_id} user")
        submitted = _parse_iso(review.get("submitted_at"), f"review {review_id} submitted_at")
        commit = _sha(review.get("commit_id"), f"review {review_id} commit_id")
        parsed.append(
            {
                "id": review_id,
                "state": state,
                "user": user,
                "submitted_at": submitted,
                "commit_id": commit,
            }
        )
    return parsed


def _current_approvals(
    reviews: Iterable[Dict[str, Any]],
    config: PolicyConfig,
    principal: Dict[str, Any],
    pr: Dict[str, Any],
    head_sha: str,
    changed_at: Optional[datetime],
) -> Tuple[List[Dict[str, Any]], List[str]]:
    author = _identity_from_user(pr.get("user"), "pull request author")
    latest: Dict[Tuple[str, int], Dict[str, Any]] = {}
    for review in sorted(reviews, key=lambda item: (item["submitted_at"], item["id"])):
        if review["state"] == "COMMENTED":
            continue
        user = review["user"]
        latest[(user["login"].lower(), user["id"])] = review

    usable: List[Dict[str, Any]] = []
    rejected: List[str] = []
    for review in latest.values():
        if review["state"] != "APPROVED":
            continue
        user = review["user"]
        login = user["login"].lower()
        if user["type"] != "User" or login.endswith("[bot]"):
            rejected.append(f"{user['login']} is automation")
            continue
        if login == author["login"].lower() and user["id"] == author["id"]:
            rejected.append(f"{user['login']} is the pull request author")
            continue
        if login == principal["login"].lower() and user["id"] == principal["id"]:
            rejected.append(f"{user['login']} is the merge principal")
            continue
        expected = config.human_for(user["login"], user["id"])
        if expected is None:
            rejected.append(f"{user['login']} is not a configured human reviewer")
            continue
        if review["commit_id"] != head_sha:
            rejected.append(f"{user['login']} approved an older head")
            continue
        if changed_at is not None and review["submitted_at"] <= changed_at:
            rejected.append(f"{user['login']} approved at or before the latest base change")
            continue
        usable.append(review)
    return usable, rejected


def _team_membership(api: Any, owner: str, login: str, cache: Dict[Tuple[str, str], bool]) -> bool:
    org, _, team = owner.partition("/")
    _need(org and team, f"CODEOWNERS team owner @{owner} is malformed")
    key = (owner.lower(), login.lower())
    if key in cache:
        return cache[key]
    path = (
        f"/orgs/{quote(org, safe='')}/teams/{quote(team, safe='')}/memberships/"
        f"{quote(login, safe='')}"
    )
    data = api(path, allow_404=True)
    if data is None:
        cache[key] = False
        return False
    _need(isinstance(data, dict), f"team membership for @{owner} and {login} is unreadable")
    state = data.get("state")
    _need(isinstance(state, str), f"team membership for @{owner} and {login} has no state")
    member = state == "active"
    cache[key] = member
    return member


def _approval_owns(
    api: Any, owners: Sequence[str], login: str, cache: Dict[Tuple[str, str], bool]
) -> bool:
    for owner in owners:
        if "/" in owner:
            if _team_membership(api, owner, login, cache):
                return True
        elif owner.lower() == login.lower():
            return True
    return False


def _require_owner_approval(
    api: Any,
    protected: Dict[str, Tuple[str, ...]],
    usable: Sequence[Dict[str, Any]],
    pr: Dict[str, Any],
) -> Dict[str, Any]:
    if not usable:
        raise ValueError(
            "protected change requires a current explicit approval from a configured human reviewer who owns every protected path. "
            f"No usable approval was found (latest rejections: {'; '.join(pr.get('_policy_rejections', [])) or 'none'}). "
            "Obtain approval from an authorized non-author human at the current head and after the latest retarget"
        )
    cache: Dict[Tuple[str, str], bool] = {}
    approved_by: Dict[str, Dict[str, Any]] = {}
    for path, owners in protected.items():
        if not owners:
            raise ValueError(
                f"protected path {path!r} has no usable owner in the destination base's .github/CODEOWNERS; "
                "add a user or team owner for it before landing"
            )
        match = None
        for review in usable:
            if _approval_owns(api, owners, review["user"]["login"], cache):
                match = review
                break
        if match is None:
            raise ValueError(
                f"protected path {path!r} needs a current approval from one of its CODEOWNERS owners "
                f"({', '.join('@' + owner for owner in owners)}); obtain that approval at the current head and after the latest retarget"
            )
        approved_by[path] = match
    reviewer = min(approved_by.values(), key=lambda item: (item["submitted_at"], item["id"]))
    return {
        "login": reviewer["user"]["login"],
        "id": reviewer["user"]["id"],
        "review_id": reviewer["id"],
        "paths": sorted(approved_by),
    }


def verify_policy(
    api: Any, pr: Any, changed_at: Any, config_dir: Any, *, inspector: Any
) -> Dict[str, Any]:
    """Verify destination protection, merge identity and human approval.

    ``api`` is the ordinary merge reader; ``inspector`` is the trusted
    operator-owned reader for the repository owner, branch and ruleset facts.
    Returns a small summary on success and raises ``ValueError`` on any refusal,
    including unreadable or incomplete inputs.
    """

    _need(callable(api), "policy verifier requires a callable GitHub API reader")
    _need(callable(inspector),
          "policy verifier requires a second callable trusted inspector reader for destination protection")
    _need(isinstance(pr, dict), "policy verifier requires the REST pull request object")
    config = load_policy_config(config_dir)

    number = _positive_int(pr.get("number"), "pull request number")
    _need(pr.get("state") == "open", "pull request must be open at merge verification")
    _need(pr.get("draft") is False, "pull request must not be a draft")
    _need(pr.get("mergeable") is True, "pull request must be conflict-free and mergeable")
    target, kind = _destination(pr)
    base = pr.get("base")
    _need(isinstance(base, dict), "pull request base is unreadable")
    base_sha = _sha(base.get("sha"), "pull request base SHA")
    head = pr.get("head")
    _need(isinstance(head, dict), "pull request head is unreadable")
    head_sha = _sha(head.get("sha"), "pull request head SHA")
    _need(isinstance(changed_at, str), "latest base change time must be an ISO string or ''")
    changed = _parse_iso(changed_at, "latest base change time") if changed_at else None

    repo = _repo(api, config)
    base_repo = base.get("repo")
    _need(isinstance(base_repo, dict), "pull request base repository is unreadable")
    _need(base_repo.get("id") == config.repository_id,
          f"pull request base repository id {base_repo.get('id')!r} is not the configured repository")
    base_full_name = base_repo.get("full_name")
    _need(isinstance(base_full_name, str) and base_full_name.lower() == config.repository_full_name.lower(),
          f"pull request base repository {base_full_name!r} is not the configured repository")
    owner = _pinned_owner(repo)
    principal = _principal(api, config, repo)
    _need(
        not (
            principal["login"].lower() == owner.login.lower()
            and principal["id"] == owner.id
        ),
        f"merge principal {principal['login']} is the repository owner; the merger and the trusted inspector must be distinct identities",
    )
    _inspector_repository(inspector, config, repo, owner)

    _, rulesets, classic = _effective_protection(api, inspector, target, repo, kind)

    entries = _read_changed_files(api, number, pr)
    codeowners = _read_codeowners(api, base_sha)
    patterns = _parse_codeowners(codeowners)
    protected = _protected_paths(entries, patterns, config)

    approval: Optional[Dict[str, Any]] = None
    if protected:
        reviews = _read_reviews(api, number)
        usable, rejected = _current_approvals(reviews, config, principal, pr, head_sha, changed)
        pr_with_rejections = dict(pr)
        pr_with_rejections["_policy_rejections"] = rejected
        approval = _require_owner_approval(api, protected, usable, pr_with_rejections)

    return {
        "destination": target,
        "destination_kind": kind,
        "principal": {"login": principal["login"], "id": principal["id"]},
        "rulesets": rulesets,
        "classic_protection": classic,
        "protected_paths": sorted(protected),
        "approval": approval,
    }
