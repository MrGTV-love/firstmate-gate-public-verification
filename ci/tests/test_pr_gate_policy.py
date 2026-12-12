#!/usr/bin/env python3
"""Unit tests for bin/fm_pr_policy.py (stdlib unittest).

The module exposes a reusable positive fixture for the real shell end-to-end
run.  Import this file by path, then::

    fixture = build_positive_fixture(tmp_path)
    verify_policy(fixture.api, fixture.pr, fixture.changed_at, fixture.config_dir,
                  inspector=fixture.inspector)

``fixture.api`` is the ordinary merge reader and ``fixture.inspector`` is the
trusted owner inspector.  Both are callables with the same keyword contract as
the production reader, and ``fixture.api.responses`` / ``fixture.inspector.responses``
are JSON-serializable, so a shell harness can serve the same facts from a fake
``gh`` binary.  The inspector response map repeats every ordinary key but adds
the pinned owner as ``/user`` and the owner's ``admin`` repository permissions.
"""

from __future__ import annotations

import base64
import copy
import importlib.util
import json
import os
import stat
import sys
import tempfile
import unittest
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence
from urllib.parse import quote

REPO_ROOT = Path(__file__).resolve().parents[2]
POLICY_PATH = REPO_ROOT / "bin/fm_pr_policy.py"
RULESET_DIR = REPO_ROOT / ".github" / "rulesets"


def load_policy_module():
    spec = importlib.util.spec_from_file_location("fm_pr_policy", str(POLICY_PATH))
    module = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


policy = load_policy_module()

REPO_ID = 1380859068
REPO = "MrGTV-love/firstmate"
HEAD_SHA = "a" * 40
BASE_SHA = "b" * 40
OLD_SHA = "c" * 40
PR_NUMBER = 9
CHANGED_AT = "2026-12-12T00:00:00Z"

PRINCIPAL = {"login": "firstmate-merge", "id": 9001, "type": "User"}
HUMAN = {"login": "reviewer", "id": 7001, "type": "User"}
SECOND_HUMAN = {"login": "other-reviewer", "id": 7002, "type": "User"}
AUTHOR = {"login": "author", "id": 8001, "type": "User"}
OWNER = {"login": "MrGTV-love", "id": 5001, "type": "User"}

CODEOWNERS_TEXT = """\
/.github/ @reviewer
/ci/ @reviewer
/bin/fm-* @reviewer
/bin/fm_* @reviewer
"""

__all__ = [
    "PolicyApi",
    "PolicyFixture",
    "build_positive_fixture",
    "build_protected_fixture",
    "policy",
    "protected_files",
    "write_policy_config",
]

FILES_PATH = f"pulls/{PR_NUMBER}/files?per_page=100"
REVIEWS_PATH = f"pulls/{PR_NUMBER}/reviews?per_page=100"
RULESETS_PATH = "rulesets?targets=branch&per_page=100"


def identity(user: Dict[str, Any]) -> Dict[str, Any]:
    return {"login": user["login"], "id": user["id"]}


def default_config() -> Dict[str, Any]:
    return {
        "repository": {"id": REPO_ID, "full_name": REPO},
        "merge_principal": identity(PRINCIPAL),
        "human_approvers": [identity(HUMAN)],
    }


def _rule(rule_type: str, parameters: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    value: Dict[str, Any] = {"type": rule_type}
    if parameters is not None:
        value["parameters"] = parameters
    return value


def _main_ruleset() -> Dict[str, Any]:
    return {
        "id": 101,
        "name": "firstmate-main-protection",
        "target": "branch",
        "enforcement": "active",
        "conditions": {"ref_name": {"include": ["refs/heads/main"], "exclude": []}},
        "bypass_actors": [],
        "current_user_can_bypass": "never",
        "rules": [
            _rule("deletion"),
            _rule("non_fast_forward"),
            _rule(
                "pull_request",
                {
                    "dismiss_stale_reviews_on_push": True,
                    "require_code_owner_review": True,
                    "require_last_push_approval": False,
                    "required_approving_review_count": 1,
                    "required_review_thread_resolution": True,
                },
            ),
            _rule(
                "required_status_checks",
                {
                    "strict_required_status_checks_policy": False,
                    "required_status_checks": [{"context": "PR Gate", "integration_id": 15368}],
                },
            ),
        ],
    }


def _integration_ruleset() -> Dict[str, Any]:
    ruleset = _main_ruleset()
    ruleset["id"] = 102
    ruleset["name"] = "firstmate-integration-protection"
    ruleset["conditions"] = {
        "ref_name": {
            "include": ["refs/heads/integration/**/*", "refs/heads/integration/*"],
            "exclude": [],
        }
    }
    ruleset["rules"].insert(0, _rule("creation"))
    status = ruleset["rules"][-1]
    status["parameters"]["strict_required_status_checks_policy"] = True
    return ruleset


def approved_review(
    user: Dict[str, Any] = HUMAN,
    *,
    review_id: int = 11,
    head: str = HEAD_SHA,
    submitted_at: str = "2026-12-12T02:00:00Z",
    state: str = "APPROVED",
) -> Dict[str, Any]:
    return {
        "id": review_id,
        "state": state,
        "user": copy.deepcopy(user),
        "submitted_at": submitted_at,
        "commit_id": head,
    }


def ordinary_file(filename: str = "docs/note.md") -> Dict[str, Any]:
    return {"filename": filename, "status": "modified"}


def _pages(items: Sequence[Any], split: bool) -> List[List[Any]]:
    values = list(items)
    if not split or len(values) < 2:
        return [values]
    midpoint = max(1, len(values) // 2)
    return [values[:midpoint], values[midpoint:]]


def write_policy_config(
    config_dir: Path,
    config: Optional[Dict[str, Any]] = None,
    *,
    principal: Dict[str, Any] = PRINCIPAL,
    humans: Sequence[Dict[str, Any]] = (HUMAN,),
    repository: Optional[Dict[str, Any]] = None,
    protected_paths: Optional[Sequence[str]] = None,
) -> Path:
    """Write the strict local policy config and return its path."""

    root = Path(config_dir)
    root.mkdir(parents=True, exist_ok=True)
    if config is None:
        data: Dict[str, Any] = {
            "repository": copy.deepcopy(repository)
            if repository is not None
            else {"id": REPO_ID, "full_name": REPO},
            "merge_principal": identity(principal),
            "human_approvers": [identity(human) for human in humans],
        }
        if protected_paths is not None:
            data["protected_paths"] = list(protected_paths)
    else:
        data = copy.deepcopy(config)
    path = root / policy.POLICY_FILENAME
    path.write_text(json.dumps(data), encoding="utf-8")
    path.chmod(0o600)
    return path


class PolicyApi:
    """Callable GitHub reader mirroring the production ``api`` contract.

    ``responses`` maps the same relative endpoint strings the module passes to
    ``api``.  Paginated endpoints hold a list of pages; ``paginate=True``
    flattens them.  A missing key or ``None`` value returns ``None`` only when
    ``allow_404=True``.
    """

    def __init__(self, responses: Optional[Dict[str, Any]] = None) -> None:
        self.responses: Dict[str, Any] = {}
        if responses:
            self.responses.update(responses)
        self.calls: List[Dict[str, Any]] = []

    def __call__(self, path: str, *, paginate: bool = False, allow_404: bool = False):
        self.calls.append({"path": path, "paginate": paginate, "allow_404": allow_404})
        if path not in self.responses:
            if allow_404:
                return None
            raise ValueError(f"GitHub could not read {path} (fixture has no response)")
        value = self.responses[path]
        if value is None:
            if allow_404:
                return None
            raise ValueError(f"GitHub could not read {path} (fixture marked 404)")
        if paginate:
            if not isinstance(value, list):
                raise ValueError(f"fixture response for {path} is not paginatable")
            if value and all(isinstance(page, list) for page in value):
                return [item for page in value for item in page]
            return list(value)
        return value

    def add(self, path: str, value: Any) -> None:
        self.responses[path] = value

    def drop(self, path: str) -> None:
        self.responses.pop(path, None)


@dataclass
class PolicyFixture:
    tmp_path: Path
    config_dir: Path
    base: str
    base_sha: str
    head: str
    changed_at: str
    rulesets: List[Dict[str, Any]]
    files: List[Dict[str, Any]]
    reviews: List[Dict[str, Any]]
    classic: Optional[Dict[str, Any]]
    branch_protected: bool
    branch_enabled: bool
    codeowners: Optional[str]
    config: Dict[str, Any]
    split_pages: bool
    changed_files_override: Optional[int]
    pr: Dict[str, Any]
    api: PolicyApi
    inspector: PolicyApi

    @property
    def branch_path(self) -> str:
        return f"branches/{quote(self.base, safe='')}"

    @property
    def protection_path(self) -> str:
        return f"{self.branch_path}/protection"

    @property
    def codeowners_path(self) -> str:
        return f"contents/.github/CODEOWNERS?ref={quote(self.base_sha, safe='')}"

    @property
    def responses(self) -> Dict[str, Any]:
        return copy.deepcopy(self.api.responses)

    @property
    def inspector_responses(self) -> Dict[str, Any]:
        return copy.deepcopy(self.inspector.responses)

    def refresh(self) -> None:
        write_policy_config(self.config_dir, self.config)

        total = len(self.files) if self.changed_files_override is None else self.changed_files_override
        self.pr = {
            "number": PR_NUMBER,
            "state": "open",
            "draft": False,
            "mergeable": True,
            "base": {
                "ref": self.base,
                "sha": self.base_sha,
                "repo": {"id": REPO_ID, "full_name": REPO},
            },
            "head": {"sha": self.head},
            "user": copy.deepcopy(AUTHOR),
            "changed_files": total,
        }

        responses: Dict[str, Any] = {
            "": {
                "id": REPO_ID,
                "full_name": REPO,
                "default_branch": "main",
                "owner": copy.deepcopy(OWNER),
                "permissions": {
                    "admin": False,
                    "maintain": False,
                    "push": True,
                    "triage": False,
                    "pull": True,
                },
            },
            "/user": copy.deepcopy(PRINCIPAL),
            f"collaborators/{PRINCIPAL['login']}/permission": {
                "permission": "write",
                "role_name": "write",
                "user": copy.deepcopy(PRINCIPAL),
            },
            RULESETS_PATH: copy.deepcopy(_pages(self.rulesets, self.split_pages)),
            FILES_PATH: copy.deepcopy(_pages(self.files, self.split_pages)),
            REVIEWS_PATH: copy.deepcopy(_pages(self.reviews, self.split_pages)),
            self.branch_path: {
                "protected": self.branch_protected,
                "protection": {
                    "enabled": self.branch_enabled,
                    "required_status_checks": {"enforcement_level": "off", "contexts": [], "checks": []},
                },
            },
        }
        if self.classic is not None:
            responses[self.protection_path] = copy.deepcopy(self.classic)
        if self.codeowners is not None:
            responses[self.codeowners_path] = {
                "type": "file",
                "encoding": "base64",
                "content": base64.b64encode(self.codeowners.encode("utf-8")).decode("ascii"),
            }

        inspector_responses = copy.deepcopy(responses)
        owner_repo = inspector_responses[""]
        owner_repo["owner"] = copy.deepcopy(OWNER)
        owner_repo["permissions"] = {
            "admin": True,
            "maintain": True,
            "push": True,
            "triage": True,
            "pull": True,
        }
        inspector_responses["/user"] = copy.deepcopy(OWNER)

        self.api = PolicyApi(responses)
        self.inspector = PolicyApi(inspector_responses)

    def set_rulesets(self, rulesets: Sequence[Dict[str, Any]]) -> None:
        self.rulesets = copy.deepcopy(list(rulesets))
        self.refresh()

    def set_files(self, files: Sequence[Dict[str, Any]]) -> None:
        self.files = copy.deepcopy(list(files))
        self.refresh()

    def set_reviews(self, reviews: Sequence[Dict[str, Any]]) -> None:
        self.reviews = copy.deepcopy(list(reviews))
        self.refresh()

    def set_config(self, config: Dict[str, Any]) -> None:
        self.config = copy.deepcopy(config)
        self.refresh()

    def set_codeowners(self, text: Optional[str]) -> None:
        self.codeowners = text
        self.refresh()


def build_positive_fixture(
    tmp_path: Path,
    *,
    base: str = "main",
    files: Optional[Sequence[Dict[str, Any]]] = None,
    reviews: Optional[Sequence[Dict[str, Any]]] = None,
    changed_at: str = CHANGED_AT,
    rulesets: Optional[Sequence[Dict[str, Any]]] = None,
    classic: Optional[Dict[str, Any]] = None,
    codeowners: Any = "default",
    config: Optional[Dict[str, Any]] = None,
    split_pages: bool = True,
    branch_protected: bool = True,
    branch_enabled: Optional[bool] = None,
) -> PolicyFixture:
    """Return a fully positive fixture (see the module docstring)."""

    if codeowners == "default":
        owners_text: Optional[str] = CODEOWNERS_TEXT
    else:
        owners_text = codeowners
    if branch_enabled is None:
        branch_enabled = classic is not None
    fixture = PolicyFixture(
        tmp_path=Path(tmp_path),
        config_dir=Path(tmp_path) / "config",
        base=base,
        base_sha=BASE_SHA,
        head=HEAD_SHA,
        changed_at=changed_at,
        rulesets=copy.deepcopy(list(rulesets)) if rulesets is not None else [_main_ruleset(), _integration_ruleset()],
        files=copy.deepcopy(list(files)) if files is not None else [ordinary_file()],
        reviews=copy.deepcopy(list(reviews)) if reviews is not None else [approved_review()],
        classic=copy.deepcopy(classic),
        branch_protected=branch_protected,
        branch_enabled=branch_enabled,
        codeowners=owners_text,
        config=copy.deepcopy(config) if config is not None else default_config(),
        split_pages=split_pages,
        changed_files_override=None,
        pr={},
        api=PolicyApi(),
        inspector=PolicyApi(),
    )
    fixture.refresh()
    return fixture


def static_ruleset(name: str, ruleset_id: int) -> Dict[str, Any]:
    data = json.loads((RULESET_DIR / name).read_text(encoding="utf-8"))
    data["id"] = ruleset_id
    data["current_user_can_bypass"] = "never"
    return data


def protected_files() -> List[Dict[str, Any]]:
    return [
        {"filename": "bin/fm_pr_policy.py", "status": "modified"},
        {"filename": "ci/pr-gate.py", "status": "modified"},
    ]


def build_protected_fixture(tmp_path: Path, **kwargs: Any) -> PolicyFixture:
    """Return a positive fixture whose diff touches protected dependencies."""

    kwargs.setdefault("files", protected_files())
    return build_positive_fixture(tmp_path, **kwargs)


class PolicyTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def fixture(self, **kwargs: Any) -> PolicyFixture:
        return build_positive_fixture(self.tmp_path, **kwargs)

    def verify(self, fixture: PolicyFixture):
        return policy.verify_policy(
            fixture.api,
            fixture.pr,
            fixture.changed_at,
            fixture.config_dir,
            inspector=fixture.inspector,
        )


class PositiveBehaviour(PolicyTestCase):
    def test_ordinary_main_change_passes_without_human_approval(self):
        fixture = self.fixture(reviews=[])
        result = self.verify(fixture)
        self.assertEqual(result["destination"], "main")
        self.assertEqual(result["destination_kind"], "main")
        self.assertFalse(result["classic_protection"])
        self.assertEqual(result["protected_paths"], [])
        self.assertIsNone(result["approval"])

    def test_complete_pagination_is_flattened(self):
        files = [ordinary_file(f"docs/note-{index}.md") for index in range(5)]
        fixture = self.fixture(files=files, split_pages=True)
        self.assertGreater(len(fixture.api.responses[FILES_PATH]), 1)
        result = self.verify(fixture)
        self.assertEqual(result["destination"], "main")

    def test_api_responses_are_json_pages(self):
        fixture = self.fixture()
        pages = fixture.responses[RULESETS_PATH]
        self.assertIsInstance(pages, list)
        self.assertTrue(pages and all(isinstance(page, list) for page in pages))
        self.assertEqual(len(fixture.api(RULESETS_PATH, paginate=True)), len(fixture.rulesets))

    def test_unrelated_codeowners_owner_does_not_expand_protection(self):
        fixture = self.fixture(
            files=[ordinary_file("docs/note.md")],
            codeowners="* @reviewer\n",
            reviews=[],
        )
        result = self.verify(fixture)
        self.assertEqual(result["protected_paths"], [])
        self.assertIsNone(result["approval"])

    def test_indirect_dependency_paths_are_protected(self):
        fixture = self.fixture(
            files=[
                {"filename": "bin/fm-other.sh", "status": "modified"},
                {"filename": "ci/other.py", "status": "modified"},
                {"filename": ".github/workflows/other.yml", "status": "modified"},
            ]
        )
        result = self.verify(fixture)
        self.assertEqual(
            result["protected_paths"],
            [".github/workflows/other.yml", "bin/fm-other.sh", "ci/other.py"],
        )
        self.assertEqual(result["approval"]["login"], HUMAN["login"])

    def test_integration_direct_and_nested_destinations(self):
        for base in ("integration/release", "integration/release/child"):
            with self.subTest(base=base):
                fixture = self.fixture(base=base)
                result = self.verify(fixture)
                self.assertEqual(result["destination"], base)
                self.assertEqual(result["destination_kind"], "integration")

    def test_protected_change_with_current_owner_approval(self):
        fixture = self.fixture(files=protected_files())
        result = self.verify(fixture)
        self.assertEqual(result["approval"]["login"], HUMAN["login"])
        self.assertEqual(
            result["protected_paths"],
            ["bin/fm_pr_policy.py", "ci/pr-gate.py"],
        )

    def test_rename_checks_old_protected_name(self):
        fixture = self.fixture(
            files=[
                {
                    "filename": "archive/merge-script.txt",
                    "previous_filename": "bin/fm-pr-merge.sh",
                    "status": "renamed",
                }
            ]
        )
        result = self.verify(fixture)
        self.assertIn("bin/fm-pr-merge.sh", result["protected_paths"])
        self.assertNotIn("archive/merge-script.txt", result["protected_paths"])

    def test_rename_refused_without_owner_approval(self):
        fixture = self.fixture(
            files=[
                {
                    "filename": "archive/merge-script.txt",
                    "previous_filename": "bin/fm-pr-merge.sh",
                    "status": "renamed",
                }
            ],
            reviews=[],
        )
        with self.assertRaisesRegex(ValueError, "protected change requires"):
            self.verify(fixture)

    def test_static_rulesets_satisfy_policy(self):
        main = static_ruleset("main.json", 201)
        integration = static_ruleset("integration.json", 202)
        for base, ruleset_id in (("main", 201), ("integration/a", 202), ("integration/a/b", 202)):
            with self.subTest(base=base):
                fixture = self.fixture(base=base, rulesets=[main, integration])
                result = self.verify(fixture)
                expected = [ruleset_id] if base == "main" else [202]
                self.assertEqual(result["rulesets"], expected)

    def test_team_owner_membership(self):
        fixture = self.fixture(
            files=protected_files(),
            codeowners="/bin/ @example/owners\n/ci/ @example/owners\n",
        )
        fixture.api.add(
            "/orgs/example/teams/owners/memberships/reviewer",
            {"state": "active", "role": "member"},
        )
        result = self.verify(fixture)
        self.assertEqual(result["approval"]["login"], HUMAN["login"])

    def test_ordinary_and_inspector_readers_are_routed_by_family(self):
        fixture = self.fixture(files=protected_files())
        self.verify(fixture)

        allowed = {"", "/user", RULESETS_PATH, fixture.branch_path, fixture.protection_path}
        for call in fixture.inspector.calls:
            self.assertIn(call["path"], allowed)
        for path in (
            FILES_PATH,
            REVIEWS_PATH,
            fixture.codeowners_path,
            "/user",
            f"collaborators/{PRINCIPAL['login']}/permission",
        ):
            self.assertIn(path, [call["path"] for call in fixture.api.calls])
        for path in (fixture.branch_path, fixture.protection_path):
            self.assertNotIn(path, [call["path"] for call in fixture.api.calls])
        for path in (FILES_PATH, REVIEWS_PATH, fixture.codeowners_path):
            self.assertNotIn(path, [call["path"] for call in fixture.inspector.calls])


class InspectorRefusals(PolicyTestCase):
    def test_hidden_merger_bypass_is_covered_by_explicit_inspector_list(self):
        fixture = self.fixture()
        fixture.rulesets[0]["bypass_actors"] = None
        fixture.refresh()
        trusted = fixture.inspector.responses[RULESETS_PATH]
        trusted[0][0]["bypass_actors"] = []
        fixture.inspector.add(RULESETS_PATH, trusted)
        result = self.verify(fixture)
        self.assertEqual(result["destination"], "main")

    def test_merger_bypass_grant_refused_with_clean_inspector(self):
        fixture = self.fixture()
        fixture.rulesets[0]["bypass_actors"] = [
            {"actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "always"}
        ]
        fixture.refresh()
        trusted = fixture.inspector.responses[RULESETS_PATH]
        trusted[0][0]["bypass_actors"] = []
        fixture.inspector.add(RULESETS_PATH, trusted)
        with self.assertRaisesRegex(ValueError, "grants bypass actors"):
            self.verify(fixture)

    def test_inspector_identity_must_match_repository_owner(self):
        fixture = self.fixture()
        fixture.inspector.add("/user", {"login": "intruder", "id": 123, "type": "User"})
        with self.assertRaisesRegex(ValueError, "is not the pinned repository owner"):
            self.verify(fixture)

    def test_inspector_repository_must_match_merger_view(self):
        fixture = self.fixture()
        repo = copy.deepcopy(fixture.inspector.responses[""])
        repo["id"] = REPO_ID + 1
        fixture.inspector.add("", repo)
        with self.assertRaises(ValueError):
            self.verify(fixture)

    def test_truncated_ruleset_inventory_refused(self):
        fixture = self.fixture()
        trusted = fixture.inspector.responses[RULESETS_PATH]
        fixture.inspector.add(RULESETS_PATH, [trusted[0][:1]])
        with self.assertRaisesRegex(ValueError, "inventory differs"):
            self.verify(fixture)

    def test_inconsistent_ruleset_detail_refused(self):
        fixture = self.fixture()
        trusted = fixture.inspector.responses[RULESETS_PATH]
        trusted[0][0]["rules"] = [
            rule for rule in trusted[0][0]["rules"] if rule["type"] != "deletion"
        ]
        fixture.inspector.add(RULESETS_PATH, trusted)
        with self.assertRaisesRegex(ValueError, "detail differs"):
            self.verify(fixture)


class DestinationRefusals(PolicyTestCase):
    def test_working_refs_and_malformed_integration_names(self):
        for base in (
            "fm/child",
            "repair/child",
            "integration",
            "integration/",
            "Integration/release",
            "integration//child",
            "integration/../child",
            "main/child",
        ):
            with self.subTest(base=base):
                fixture = self.fixture(base=base)
                with self.assertRaises(ValueError):
                    self.verify(fixture)


class ProtectionRefusals(PolicyTestCase):
    def test_hidden_bypass_list_refused(self):
        fixture = self.fixture()
        fixture.rulesets[0]["bypass_actors"] = None
        fixture.refresh()
        with self.assertRaisesRegex(ValueError, "does not expose its bypass actors"):
            self.verify(fixture)

    def test_nonempty_bypass_actor_refused(self):
        fixture = self.fixture()
        fixture.rulesets[0]["bypass_actors"] = [
            {"actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "always"}
        ]
        fixture.refresh()
        with self.assertRaisesRegex(ValueError, "grants bypass actors"):
            self.verify(fixture)

    def test_current_user_can_bypass_refused(self):
        fixture = self.fixture()
        fixture.rulesets[0]["current_user_can_bypass"] = "pull_requests_only"
        fixture.refresh()
        with self.assertRaisesRegex(ValueError, "merge principal can bypass"):
            self.verify(fixture)

    def test_missing_pr_gate_binding_refused(self):
        fixture = self.fixture()
        status = fixture.rulesets[0]["rules"][-1]
        status["parameters"]["required_status_checks"][0]["integration_id"] = 999
        fixture.refresh()
        with self.assertRaisesRegex(ValueError, "PR Gate.*15368"):
            self.verify(fixture)

    def test_missing_deletion_and_history_protection_refused(self):
        expected = {
            "deletion": "deletion protection",
            "non_fast_forward": "non-fast-forward protection",
        }
        for rule_type, message in expected.items():
            with self.subTest(rule_type=rule_type):
                fixture = self.fixture()
                fixture.rulesets[0]["rules"] = [
                    rule for rule in fixture.rulesets[0]["rules"] if rule["type"] != rule_type
                ]
                fixture.refresh()
                with self.assertRaisesRegex(ValueError, message):
                    self.verify(fixture)

    def test_integration_requires_creation_protection(self):
        fixture = self.fixture(base="integration/a")
        fixture.rulesets[1]["rules"] = [
            rule for rule in fixture.rulesets[1]["rules"] if rule["type"] != "creation"
        ]
        fixture.refresh()
        with self.assertRaisesRegex(ValueError, "creation protection"):
            self.verify(fixture)

    def test_integration_requires_strict_or_queue(self):
        fixture = self.fixture(base="integration/a")
        fixture.rulesets[1]["rules"][-1]["parameters"]["strict_required_status_checks_policy"] = False
        fixture.refresh()
        with self.assertRaisesRegex(ValueError, "up-to-date status checks or a verified merge queue"):
            self.verify(fixture)

    def test_ruleset_wrong_destination_does_not_cover(self):
        fixture = self.fixture(base="integration/a")
        fixture.rulesets[1]["conditions"]["ref_name"]["include"] = ["refs/heads/integration/other/*"]
        fixture.refresh()
        with self.assertRaisesRegex(ValueError, "no active applicable ruleset"):
            self.verify(fixture)

    def test_classic_protection_must_enforce_for_admins(self):
        classic = {
            "enforce_admins": {"enabled": False},
            "required_pull_request_reviews": {
                "require_code_owner_reviews": True,
                "dismiss_stale_reviews": True,
            },
            "required_status_checks": {
                "strict": False,
                "checks": [{"context": "PR Gate", "app_id": 15368}],
            },
            "allow_deletions": {"enabled": False},
            "allow_force_pushes": {"enabled": False},
        }
        fixture = self.fixture(classic=classic)
        with self.assertRaisesRegex(ValueError, "does not enforce for administrators"):
            self.verify(fixture)

    def test_classic_bypass_pull_request_allowances_refused(self):
        classic = {
            "enforce_admins": {"enabled": True},
            "required_pull_request_reviews": {
                "require_code_owner_reviews": True,
                "dismiss_stale_reviews": True,
                "bypass_pull_request_allowances": {
                    "users": [{"login": "bypasser"}],
                    "teams": [],
                    "apps": [],
                },
            },
            "required_status_checks": {
                "strict": False,
                "checks": [{"context": "PR Gate", "app_id": 15368}],
            },
            "allow_deletions": {"enabled": False},
            "allow_force_pushes": {"enabled": False},
        }
        fixture = self.fixture(classic=classic)
        with self.assertRaisesRegex(ValueError, "bypass pull-request allowances"):
            self.verify(fixture)

    def test_classic_protection_enabled_with_clean_rulesets_passes(self):
        classic = {
            "enforce_admins": {"enabled": True},
            "required_pull_request_reviews": {
                "require_code_owner_reviews": True,
                "dismiss_stale_reviews": True,
            },
            "required_status_checks": {
                "strict": False,
                "checks": [{"context": "PR Gate", "app_id": 15368}],
            },
            "allow_deletions": {"enabled": False},
            "allow_force_pushes": {"enabled": False},
        }
        fixture = self.fixture(classic=classic)
        result = self.verify(fixture)
        self.assertTrue(result["classic_protection"])

    def test_classic_protection_summary_enabled_but_detail_404_refused(self):
        fixture = self.fixture(classic=None, branch_protected=True, branch_enabled=True)
        with self.assertRaisesRegex(ValueError, "protection details returned 404"):
            self.verify(fixture)

    def test_ruleset_only_summary_with_disabled_classic_passes(self):
        fixture = self.fixture(classic=None, branch_protected=True, branch_enabled=False)
        result = self.verify(fixture)
        self.assertFalse(result["classic_protection"])


class IdentityRefusals(PolicyTestCase):
    def test_principal_mismatch_refused(self):
        fixture = self.fixture()
        fixture.api.add("/user", {"login": "someone-else", "id": 1, "type": "User"})
        with self.assertRaisesRegex(ValueError, "is not the configured merge principal"):
            self.verify(fixture)

    def test_admin_principal_refused(self):
        fixture = self.fixture()
        repo = copy.deepcopy(fixture.api.responses[""])
        repo["permissions"]["admin"] = True
        fixture.api.add("", repo)
        with self.assertRaisesRegex(ValueError, "repository administration rights"):
            self.verify(fixture)

    def test_collaborator_admin_refused(self):
        fixture = self.fixture()
        fixture.api.add(
            f"collaborators/{PRINCIPAL['login']}/permission",
            {"permission": "admin", "role_name": "admin"},
        )
        with self.assertRaisesRegex(ValueError, "resolves to repository admin"):
            self.verify(fixture)

    def test_collaborator_read_role_refused(self):
        fixture = self.fixture()
        fixture.api.add(
            f"collaborators/{PRINCIPAL['login']}/permission",
            {"permission": "read", "role_name": "read"},
        )
        with self.assertRaisesRegex(ValueError, "not the write role"):
            self.verify(fixture)

    def test_principal_without_push_refused(self):
        fixture = self.fixture()
        repo = copy.deepcopy(fixture.api.responses[""])
        repo["permissions"]["push"] = False
        fixture.api.add("", repo)
        with self.assertRaisesRegex(ValueError, "write \\(push\\) permission"):
            self.verify(fixture)


class DiffRefusals(PolicyTestCase):
    def test_incomplete_diff_coverage_refused(self):
        fixture = self.fixture()
        fixture.changed_files_override = 2
        fixture.refresh()
        with self.assertRaisesRegex(ValueError, "incomplete diff coverage"):
            self.verify(fixture)

    def test_duplicate_file_refused(self):
        files = [ordinary_file("docs/a.md"), ordinary_file("docs/a.md")]
        fixture = self.fixture(files=files, split_pages=False)
        with self.assertRaisesRegex(ValueError, "duplicate changed file"):
            self.verify(fixture)

    def test_unknown_status_refused(self):
        fixture = self.fixture(files=[{"filename": "docs/a.md", "status": "mystery"}])
        with self.assertRaisesRegex(ValueError, "unreadable status"):
            self.verify(fixture)

    def test_rename_without_previous_name_refused(self):
        fixture = self.fixture(files=[{"filename": "docs/a.md", "status": "renamed"}])
        with self.assertRaisesRegex(ValueError, "previous name"):
            self.verify(fixture)

    def test_missing_codeowners_refused(self):
        fixture = self.fixture(files=protected_files(), codeowners=None)
        with self.assertRaisesRegex(ValueError, "no .github/CODEOWNERS"):
            self.verify(fixture)

    def test_protected_path_without_owner_refused(self):
        fixture = self.fixture(
            files=protected_files(),
            codeowners="/docs/ @reviewer\n",
        )
        with self.assertRaisesRegex(ValueError, "has no usable owner"):
            self.verify(fixture)

    def test_type_change_on_dependency_requires_owner_approval(self):
        fixture = self.fixture(
            files=[{"filename": "bin/fm-pr-merge.sh", "status": "changed"}],
            codeowners="/bin/fm-* @reviewer\n",
            reviews=[],
        )
        with self.assertRaisesRegex(ValueError, "protected change requires"):
            self.verify(fixture)


class ApprovalRefusals(PolicyTestCase):
    def test_missing_approval_refused(self):
        fixture = self.fixture(files=protected_files(), reviews=[])
        with self.assertRaisesRegex(ValueError, "protected change requires"):
            self.verify(fixture)

    def test_author_approval_refused(self):
        config = default_config()
        config["human_approvers"].append(identity(AUTHOR))
        fixture = self.fixture(
            files=protected_files(),
            reviews=[approved_review(AUTHOR)],
            config=config,
        )
        with self.assertRaisesRegex(ValueError, "author"):
            self.verify(fixture)

    def test_bot_approval_refused(self):
        bot = {"login": "dependabot[bot]", "id": 4999, "type": "Bot"}
        fixture = self.fixture(
            files=protected_files(),
            reviews=[approved_review(bot)],
        )
        with self.assertRaisesRegex(ValueError, "automation"):
            self.verify(fixture)

    def test_unconfigured_approval_refused(self):
        fixture = self.fixture(
            files=protected_files(),
            reviews=[approved_review(SECOND_HUMAN)],
        )
        with self.assertRaisesRegex(ValueError, "not a configured human reviewer"):
            self.verify(fixture)

    def test_configured_human_who_is_not_owner_refused(self):
        config = default_config()
        config["human_approvers"].append(identity(SECOND_HUMAN))
        fixture = self.fixture(
            files=protected_files(),
            reviews=[approved_review(SECOND_HUMAN)],
            config=config,
        )
        with self.assertRaisesRegex(ValueError, "@reviewer"):
            self.verify(fixture)

    def test_stale_head_approval_refused(self):
        fixture = self.fixture(
            files=protected_files(),
            reviews=[approved_review(head=OLD_SHA)],
        )
        with self.assertRaisesRegex(ValueError, "older head"):
            self.verify(fixture)

    def test_approval_before_latest_base_change_refused(self):
        fixture = self.fixture(
            files=protected_files(),
            reviews=[approved_review(submitted_at="2026-12-11T23:00:00Z")],
        )
        with self.assertRaisesRegex(ValueError, "before the latest base change"):
            self.verify(fixture)
        fixture.set_reviews([approved_review(submitted_at=CHANGED_AT)])
        with self.assertRaisesRegex(ValueError, "at or before the latest base change"):
            self.verify(fixture)

    def test_later_changes_requested_revokes_approval(self):
        reviews = [
            approved_review(review_id=11),
            approved_review(review_id=12, state="CHANGES_REQUESTED", submitted_at="2026-12-12T03:00:00Z"),
        ]
        fixture = self.fixture(files=protected_files(), reviews=reviews)
        with self.assertRaisesRegex(ValueError, "protected change requires"):
            self.verify(fixture)

    def test_dismissed_approval_does_not_count(self):
        reviews = [
            approved_review(review_id=11),
            approved_review(review_id=12, state="DISMISSED", submitted_at="2026-12-12T03:00:00Z"),
        ]
        fixture = self.fixture(files=protected_files(), reviews=reviews)
        with self.assertRaisesRegex(ValueError, "protected change requires"):
            self.verify(fixture)

    def test_comment_after_approval_does_not_revoke_it(self):
        reviews = [
            approved_review(review_id=11),
            approved_review(review_id=12, state="COMMENTED", submitted_at="2026-12-12T03:00:00Z"),
        ]
        fixture = self.fixture(files=protected_files(), reviews=reviews)
        result = self.verify(fixture)
        self.assertEqual(result["approval"]["review_id"], 11)

    def test_team_owner_404_refused(self):
        fixture = self.fixture(
            files=protected_files(),
            codeowners="/bin/ @example/owners\n/ci/ @example/owners\n",
        )
        fixture.api.add("/orgs/example/teams/owners/memberships/reviewer", None)
        with self.assertRaisesRegex(ValueError, "@example/owners"):
            self.verify(fixture)


class ConfigRefusals(PolicyTestCase):
    def test_missing_config_refused(self):
        fixture = self.fixture()
        (fixture.config_dir / policy.POLICY_FILENAME).unlink()
        with self.assertRaisesRegex(ValueError, "is missing"):
            self.verify(fixture)

    def test_unknown_config_key_refused(self):
        config = default_config()
        config["allow_everything"] = True
        fixture = self.fixture(config=config)
        with self.assertRaisesRegex(ValueError, "unknown keys"):
            self.verify(fixture)

    def test_group_writable_config_refused(self):
        fixture = self.fixture()
        path = fixture.config_dir / policy.POLICY_FILENAME
        path.chmod(0o660)
        with self.assertRaisesRegex(ValueError, "writable by group or others"):
            self.verify(fixture)

    def test_group_writable_config_dir_refused(self):
        fixture = self.fixture()
        fixture.config_dir.chmod(0o770)
        with self.assertRaisesRegex(ValueError, r"config directory .* writable"):
            self.verify(fixture)

    def test_principal_in_human_list_refused(self):
        config = default_config()
        config["human_approvers"].append(identity(PRINCIPAL))
        fixture = self.fixture(config=config)
        with self.assertRaisesRegex(ValueError, "must not authorize the merge principal"):
            self.verify(fixture)

    def test_bot_in_human_list_refused(self):
        config = default_config()
        config["human_approvers"].append({"login": "automation[bot]", "id": 4999})
        fixture = self.fixture(config=config)
        with self.assertRaisesRegex(ValueError, "is automation"):
            self.verify(fixture)


if __name__ == "__main__":
    unittest.main()
