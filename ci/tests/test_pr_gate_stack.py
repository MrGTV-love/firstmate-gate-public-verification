#!/usr/bin/env python3
"""Behavioral tests for stacked-child replay and retarget verification."""

from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
REPLAY = ROOT / "bin/fm-pr-rebase-child.py"
STACK = ROOT / "bin/fm_pr_stack.py"


def load_stack_module():
    spec = importlib.util.spec_from_file_location("fm_pr_stack_under_test", str(STACK))
    module = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(module)
    return module


stack = load_stack_module()

BASE = "a" * 40
PARENT_BASE = "b" * 40
PARENT_HEAD = "c" * 40
CHILD_HEAD = "d" * 40
SQUASH = "e" * 40
MERGE_BASE = "f" * 40
OTHER = "9" * 40
QUERY = "pulls?state=closed&base=main&per_page=100"


class FakeApi:
    def __init__(self, routes):
        self.routes = dict(routes)
        self.calls = []

    def __call__(self, path, *, paginate=False, allow_404=False):
        self.calls.append((path, paginate, allow_404))
        if path not in self.routes:
            raise AssertionError(f"unexpected GitHub API path: {path}")
        value = self.routes[path]
        if isinstance(value, BaseException):
            raise value
        if value is None and allow_404:
            return None
        return value


def pull(base_ref="main", base_sha=BASE, head=CHILD_HEAD, state="open", number=9):
    return {
        "number": number,
        "state": state,
        "base": {"ref": base_ref, "sha": base_sha},
        "head": {"sha": head},
    }


def passed_pr():
    return {"number": 9, "base": {"ref": "main", "sha": BASE}, "head": {"sha": CHILD_HEAD}}


def merged_parent(number=5, head=PARENT_HEAD, merge=SQUASH, ref="repair/parent"):
    return {
        "number": number,
        "state": "closed",
        "base": {"ref": "main"},
        "head": {"ref": ref, "sha": head},
        "merge_commit_sha": merge,
        "merged_at": "2026-12-12T00:00:00Z",
    }


def merge_commit(parents):
    return {"sha": SQUASH, "parents": [{"sha": value} for value in parents]}


def comparison(status, merge_base):
    return {"status": status, "merge_base_commit": {"sha": merge_base}}


class RetargetTests(unittest.TestCase):
    def test_same_target_is_allowed_without_history_lookup(self):
        api = FakeApi({"pulls/9": pull()})
        proof = stack.verify_retarget(api, passed_pr(), "main")
        self.assertTrue(proof["verified"])
        self.assertEqual(proof["reason"], "same-target")
        self.assertEqual([path for path, _, _ in api.calls], ["pulls/9"])

    def test_no_merged_parent_allows_same_head_retarget(self):
        api = FakeApi({"pulls/9": pull(), QUERY: []})
        proof = stack.verify_retarget(api, passed_pr(), "repair/parent")
        self.assertEqual(proof["reason"], "no-merged-parent")
        self.assertEqual(proof["head"], CHILD_HEAD)

    def test_closed_unmerged_parent_is_ignored(self):
        row = merged_parent()
        row["merged_at"] = None
        api = FakeApi({"pulls/9": pull(), QUERY: [row]})
        proof = stack.verify_retarget(api, passed_pr(), "repair/parent")
        self.assertEqual(proof["reason"], "no-merged-parent")

    def test_unrelated_previous_ref_is_ignored(self):
        api = FakeApi({"pulls/9": pull(), QUERY: [merged_parent(ref="repair/other")]})
        proof = stack.verify_retarget(api, passed_pr(), "repair/parent")
        self.assertEqual(proof["reason"], "no-merged-parent")

    def test_preserved_merge_parent_allows_retarget(self):
        api = FakeApi(
            {
                "pulls/9": pull(),
                QUERY: [merged_parent()],
                f"commits/{SQUASH}": merge_commit([PARENT_BASE, PARENT_HEAD]),
                f"compare/{PARENT_HEAD}...{BASE}": comparison("ahead", PARENT_HEAD),
            }
        )
        proof = stack.verify_retarget(api, passed_pr(), "repair/parent")
        self.assertEqual(proof["reason"], "parent-history-preserved")
        self.assertEqual(proof["parent"]["number"], 5)

    def test_unrebased_child_after_squash_is_blocked(self):
        api = FakeApi(
            {
                "pulls/9": pull(),
                QUERY: [merged_parent()],
                f"commits/{SQUASH}": merge_commit([PARENT_BASE]),
                f"compare/{PARENT_HEAD}...{BASE}": comparison("diverged", MERGE_BASE),
                f"compare/{CHILD_HEAD}...{PARENT_HEAD}": comparison("behind", PARENT_HEAD),
            }
        )
        with self.assertRaisesRegex(ValueError, r"unrebased|still contains|Replay only"):
            stack.verify_retarget(api, passed_pr(), "repair/parent")

    def test_replayed_child_after_squash_is_allowed(self):
        api = FakeApi(
            {
                "pulls/9": pull(),
                QUERY: [merged_parent()],
                f"commits/{SQUASH}": merge_commit([PARENT_BASE]),
                f"compare/{PARENT_HEAD}...{BASE}": comparison("diverged", MERGE_BASE),
                f"compare/{CHILD_HEAD}...{PARENT_HEAD}": comparison("diverged", MERGE_BASE),
                f"compare/{MERGE_BASE}...{BASE}": comparison("ahead", MERGE_BASE),
            }
        )
        proof = stack.verify_retarget(api, passed_pr(), "repair/parent")
        self.assertEqual(proof["reason"], "child-rebased")

    def test_child_forked_at_parent_base_is_allowed(self):
        api = FakeApi(
            {
                "pulls/9": pull(),
                QUERY: [merged_parent()],
                f"commits/{SQUASH}": merge_commit([PARENT_BASE]),
                f"compare/{PARENT_HEAD}...{BASE}": comparison("diverged", PARENT_BASE),
                f"compare/{CHILD_HEAD}...{PARENT_HEAD}": comparison("diverged", PARENT_BASE),
                f"compare/{PARENT_BASE}...{BASE}": comparison("ahead", PARENT_BASE),
            }
        )
        proof = stack.verify_retarget(api, passed_pr(), "repair/parent")
        self.assertEqual(proof["reason"], "child-rebased")

    def test_multiple_squashed_parents_are_ambiguous(self):
        second_head = "8" * 40
        second_squash = "7" * 40
        api = FakeApi(
            {
                "pulls/9": pull(),
                QUERY: [merged_parent(), merged_parent(number=6, head=second_head, merge=second_squash)],
                f"commits/{SQUASH}": merge_commit([PARENT_BASE]),
                f"commits/{second_squash}": {"sha": second_squash, "parents": [{"sha": PARENT_BASE}]},
            }
        )
        with self.assertRaisesRegex(ValueError, r"ambiguous|multiple"):
            stack.verify_retarget(api, passed_pr(), "repair/parent")

    def test_missing_merge_commit_sha_is_rejected(self):
        row = merged_parent()
        row["merge_commit_sha"] = None
        api = FakeApi({"pulls/9": pull(), QUERY: [row]})
        with self.assertRaisesRegex(ValueError, r"merge commit"):
            stack.verify_retarget(api, passed_pr(), "repair/parent")

    def test_merge_commit_without_parent_head_is_ambiguous(self):
        api = FakeApi(
            {
                "pulls/9": pull(),
                QUERY: [merged_parent()],
                f"commits/{SQUASH}": merge_commit([PARENT_BASE, OTHER]),
            }
        )
        with self.assertRaisesRegex(ValueError, r"ambiguous|merge commit"):
            stack.verify_retarget(api, passed_pr(), "repair/parent")

    def test_malformed_merge_base_is_rejected(self):
        api = FakeApi(
            {
                "pulls/9": pull(),
                QUERY: [merged_parent()],
                f"commits/{SQUASH}": merge_commit([PARENT_BASE]),
                f"compare/{PARENT_HEAD}...{BASE}": {"status": "ahead", "merge_base_commit": "not-a-row"},
            }
        )
        with self.assertRaisesRegex(ValueError, r"merge base"):
            stack.verify_retarget(api, passed_pr(), "repair/parent")

    def test_malformed_parent_row_is_rejected(self):
        api = FakeApi(
            {
                "pulls/9": pull(),
                QUERY: [merged_parent()],
                f"commits/{SQUASH}": {"sha": SQUASH, "parents": ["not-a-row"]},
            }
        )
        with self.assertRaisesRegex(ValueError, r"malformed parent"):
            stack.verify_retarget(api, passed_pr(), "repair/parent")

    def test_unknown_comparison_status_is_rejected(self):
        api = FakeApi(
            {
                "pulls/9": pull(),
                QUERY: [merged_parent()],
                f"commits/{SQUASH}": merge_commit([PARENT_BASE]),
                f"compare/{PARENT_HEAD}...{BASE}": {"status": "odd", "merge_base_commit": {"sha": MERGE_BASE}},
            }
        )
        with self.assertRaisesRegex(ValueError, r"unknown comparison"):
            stack.verify_retarget(api, passed_pr(), "repair/parent")

    def test_inconsistent_comparison_is_rejected(self):
        api = FakeApi(
            {
                "pulls/9": pull(),
                QUERY: [merged_parent()],
                f"commits/{SQUASH}": merge_commit([PARENT_BASE]),
                f"compare/{PARENT_HEAD}...{BASE}": comparison("ahead", MERGE_BASE),
            }
        )
        with self.assertRaisesRegex(ValueError, r"inconsistent"):
            stack.verify_retarget(api, passed_pr(), "repair/parent")

    def test_stale_head_is_rejected(self):
        api = FakeApi({"pulls/9": pull(head=OTHER)})
        with self.assertRaisesRegex(ValueError, r"head is now"):
            stack.verify_retarget(api, passed_pr(), "repair/parent")

    def test_stale_base_is_rejected(self):
        api = FakeApi({"pulls/9": pull(base_ref="integration/next")})
        with self.assertRaisesRegex(ValueError, r"now targets"):
            stack.verify_retarget(api, passed_pr(), "repair/parent")

    def test_closed_pr_is_rejected(self):
        api = FakeApi({"pulls/9": pull(state="closed")})
        with self.assertRaisesRegex(ValueError, r"not open"):
            stack.verify_retarget(api, passed_pr(), "repair/parent")

    def test_owner_prefixed_previous_ref_is_normalized(self):
        api = FakeApi(
            {
                "pulls/9": pull(),
                QUERY: [merged_parent()],
                f"commits/{SQUASH}": merge_commit([PARENT_BASE, PARENT_HEAD]),
                f"compare/{PARENT_HEAD}...{BASE}": comparison("ahead", PARENT_HEAD),
            }
        )
        proof = stack.verify_retarget(api, passed_pr(), "example:repair/parent")
        self.assertEqual(proof["reason"], "parent-history-preserved")


class GitRepository(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="fm-stack-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.env = dict(
            os.environ,
            HOME=str(self.home),
            GIT_CONFIG_NOSYSTEM="1",
            GIT_AUTHOR_NAME="Fixture Author",
            GIT_AUTHOR_EMAIL="fixture@example.invalid",
            GIT_COMMITTER_NAME="Fixture Committer",
            GIT_COMMITTER_EMAIL="fixture@example.invalid",
            TZ="UTC",
            PYTHONDONTWRITEBYTECODE="1",
        )
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Fixture Committer")
        self.git("config", "user.email", "fixture@example.invalid")

    def git(self, *args, check=True, input=None):
        proc = subprocess.run(
            ["git", "-C", str(self.repo), *args],
            input=input,
            text=True,
            capture_output=True,
            env=self.env,
        )
        if check and proc.returncode != 0:
            self.fail(f"git {' '.join(args)} failed: {proc.stderr}{proc.stdout}")
        return proc

    def write(self, path, text):
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.sha()

    def sha(self, ref="HEAD"):
        return self.git("rev-parse", ref).stdout.strip()

    def checkout(self, ref, new=None):
        args = ["checkout", "-q"]
        if new:
            args += ["-b", new]
        args.append(ref)
        self.git(*args)

    def refs(self):
        return self.git("for-each-ref", "--format=%(refname) %(objectname)", "refs/heads").stdout

    def build_stack(self, *, conflict=False):
        self.write("base.txt", "base\n")
        if conflict:
            self.write("shared.txt", "one\n")
        base = self.commit("base")
        self.checkout(base, new="repair/parent")
        self.write("parent-one.txt", "one\n")
        fork_point = self.commit("parent one")
        self.checkout(fork_point, new="fm/child")
        if conflict:
            self.write("shared.txt", "child\n")
            self.commit("child edits shared")
        else:
            self.write("child-one.txt", "one\n")
            self.commit("child one")
            self.write("child-two.txt", "two\n")
            self.commit("child two")
        child_head = self.sha()
        self.checkout("repair/parent")
        self.write("parent-two.txt", "two\n")
        parent_tip = self.commit("parent two")
        self.checkout("main")
        if conflict:
            self.write("shared.txt", "main\n")
        else:
            self.write("main-only.txt", "main\n")
        advance = self.commit("main advance")
        self.git("merge", "--squash", "repair/parent")
        onto = self.commit("squash parent")
        return {
            "base": base,
            "advance": advance,
            "fork_point": fork_point,
            "child_head": child_head,
            "parent_tip": parent_tip,
            "onto": onto,
            "parent_squash": onto,
        }

    def replay(self, fixture, *extra, check=True, env=None):
        args = [
            sys.executable,
            str(REPLAY),
            "--repo",
            str(self.repo),
            "--onto",
            fixture["onto"],
            "--parent-tip",
            fixture["parent_tip"],
            "--parent-squash",
            fixture["parent_squash"],
            "--fork-point",
            fixture["fork_point"],
            "--child-head",
            fixture["child_head"],
            *extra,
        ]
        proc = subprocess.run(args, text=True, capture_output=True, env=env or self.env)
        if check:
            self.assertEqual(proc.returncode, 0, (proc.stdout, proc.stderr))
        return proc

    def path_at(self, commit, path, repo=None):
        proc = subprocess.run(
            ["git", "-C", str(repo or self.repo), "show", f"{commit}:{path}"],
            text=True,
            capture_output=True,
            env=self.env,
        )
        return proc.stdout if proc.returncode == 0 else None


class ReplayTests(GitRepository):
    def test_replays_only_child_delta_and_preserves_original_refs(self):
        fixture = self.build_stack()
        before = self.refs()
        proc = self.replay(fixture, "--json")
        proof = json.loads(proc.stdout)
        self.assertTrue(proof["verified"])
        self.assertIsNone(proof["branch"])
        self.assertEqual(proof["child"]["paths"], ["child-one.txt", "child-two.txt"])
        self.assertEqual(proof["parent"]["only_paths"], ["parent-one.txt", "parent-two.txt"])
        result = proof["result"]["head"]
        self.assertNotEqual(result, fixture["onto"])
        self.assertEqual(
            set(self.git("diff", "--name-only", fixture["onto"], result).stdout.split()),
            {"child-one.txt", "child-two.txt"},
        )
        self.assertEqual(self.path_at(result, "child-one.txt"), "one\n")
        self.assertEqual(self.path_at(result, "child-two.txt"), "two\n")
        self.assertEqual(self.path_at(result, "parent-two.txt"), "two\n")
        self.assertEqual(self.path_at(result, "parent-two.txt"), self.path_at(fixture["onto"], "parent-two.txt"))
        self.assertEqual(self.refs(), before)
        self.assertNotEqual(self.git("show-ref", "--verify", "refs/heads/fm/replayed", check=False).returncode, 0)

    def test_replays_onto_a_later_main_tip_after_the_squash(self):
        fixture = self.build_stack()
        self.checkout("main")
        self.write("later.txt", "later\n")
        later = self.commit("later main advance")
        fixture["onto"] = later
        before = self.refs()
        proc = self.replay(fixture, "--json")
        proof = json.loads(proc.stdout)
        self.assertTrue(proof["verified"])
        result = proof["result"]["head"]
        self.assertEqual(
            set(self.git("diff", "--name-only", later, result).stdout.split()),
            {"child-one.txt", "child-two.txt"},
        )
        self.assertEqual(self.path_at(result, "later.txt"), "later\n")
        self.assertEqual(self.path_at(result, "parent-two.txt"), self.path_at(later, "parent-two.txt"))
        self.assertEqual(self.refs(), before)

    def test_conflicting_child_is_refused_without_refs_or_branch(self):
        fixture = self.build_stack(conflict=True)
        before = self.refs()
        proc = self.replay(fixture, "--branch", "fm/replayed", check=False)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("conflict", proc.stderr.lower())
        self.assertEqual(self.refs(), before)

    def test_wrong_fork_point_is_refused(self):
        fixture = self.build_stack()
        proc = self.replay(fixture, "--fork-point", fixture["base"], check=False)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("actual merge base", proc.stderr)

    def test_wrong_target_is_refused(self):
        fixture = self.build_stack()
        proc = self.replay(fixture, "--onto", fixture["advance"], check=False)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("does not contain the parent squash", proc.stderr)

    def test_wrong_parent_tip_is_refused_by_squash_proof(self):
        fixture = self.build_stack()
        proc = self.replay(fixture, "--parent-tip", fixture["fork_point"], check=False)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("does not match the merge", proc.stderr)

    def test_merge_landing_is_refused_instead_of_replayed(self):
        self.write("base.txt", "base\n")
        base = self.commit("base")
        self.checkout(base, new="repair/parent")
        self.write("parent-one.txt", "one\n")
        fork_point = self.commit("parent one")
        self.checkout(fork_point, new="fm/child")
        self.write("child-one.txt", "one\n")
        child_head = self.commit("child one")
        self.checkout("main")
        self.write("main-only.txt", "main\n")
        self.commit("main advance")
        self.git("merge", "--no-ff", "repair/parent", "-m", "merge parent")
        onto = self.sha()
        fixture = {
            "onto": onto,
            "parent_tip": fork_point,
            "parent_squash": onto,
            "fork_point": fork_point,
            "child_head": child_head,
        }
        proc = self.replay(fixture, check=False)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("not a squash landing", proc.stderr)

    def test_empty_child_commit_is_refused(self):
        fixture = self.build_stack()
        self.checkout("fm/child")
        self.git("commit", "--allow-empty", "-q", "-m", "empty")
        fixture["child_head"] = self.sha()
        proc = self.replay(fixture, check=False)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("empty", proc.stderr)

    def test_child_duplicating_parent_commit_is_refused(self):
        fixture = self.build_stack()
        self.checkout("fm/child")
        self.git("cherry-pick", fixture["parent_tip"])
        fixture["child_head"] = self.sha()
        before = self.refs()
        proc = self.replay(fixture, check=False)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("patch-identical", proc.stderr)
        self.assertEqual(self.refs(), before)

    def test_existing_local_branch_is_refused(self):
        fixture = self.build_stack()
        self.git("branch", "fm/replayed", fixture["base"])
        before = self.refs()
        proc = self.replay(fixture, "--branch", "fm/replayed", check=False)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("already exists", proc.stderr)
        self.assertEqual(self.git("rev-parse", "refs/heads/fm/replayed").stdout.strip(), fixture["base"])
        self.assertEqual(self.refs(), before)

    def test_nonworking_branch_name_is_refused(self):
        fixture = self.build_stack()
        proc = self.replay(fixture, "--branch", "feature/replay", check=False)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("fm/ or repair/", proc.stderr)

    def test_mutable_ref_is_refused_as_proof_input(self):
        fixture = self.build_stack()
        proc = self.replay(fixture, "--onto", "main", check=False)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("immutable", proc.stderr)

    def build_remote(self):
        remote = self.root / "remote.git"
        subprocess.run(["git", "init", "-q", "--bare", str(remote)], check=True, env=self.env)
        self.git("remote", "add", "origin", str(remote))
        self.git("push", "-q", "origin", "--all")
        return remote

    def install_fake_gh(self):
        fakebin = self.root / "fakebin"
        fakebin.mkdir()
        log = self.root / "gh-log.json"
        gh = fakebin / "gh"
        gh.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            "with open(os.environ['GH_LOG'], 'w', encoding='utf-8') as handle:\n"
            "    json.dump(sys.argv[1:], handle)\n"
            "print('https://github.com/example/firstmate/pull/101')\n"
        )
        gh.chmod(0o755)
        env = dict(self.env, PATH=str(fakebin) + os.pathsep + os.environ.get("PATH", ""), GH_LOG=str(log))
        return env, log

    def test_publish_pushes_fresh_ref_without_force_and_links_original(self):
        fixture = self.build_stack()
        local_before = self.refs()
        remote = self.build_remote()
        remote_before = subprocess.run(
            ["git", "-C", str(remote), "for-each-ref", "--format=%(refname) %(objectname)"],
            text=True,
            capture_output=True,
            env=self.env,
        ).stdout
        env, log = self.install_fake_gh()
        original = "https://github.com/example/firstmate/pull/7"
        proc = self.replay(
            fixture,
            "--branch",
            "fm/replayed",
            "--publish",
            "--base",
            "main",
            "--original-pr",
            original,
            "--pr-repo",
            "example/firstmate",
            "--json",
            env=env,
        )
        proof = json.loads(proc.stdout)
        result = proof["result"]["head"]
        self.assertEqual(proof["replacement"]["url"], "https://github.com/example/firstmate/pull/101")
        remote_after = subprocess.run(
            ["git", "-C", str(remote), "for-each-ref", "--format=%(refname) %(objectname)"],
            text=True,
            capture_output=True,
            env=self.env,
        ).stdout
        published = subprocess.run(
            ["git", "-C", str(remote), "rev-parse", "refs/heads/fm/replayed"],
            text=True,
            capture_output=True,
            env=self.env,
        ).stdout.strip()
        self.assertEqual(published, result)
        for line in remote_before.splitlines():
            self.assertIn(line, remote_after)
        self.assertEqual(self.git("rev-parse", "refs/heads/fm/replayed").stdout.strip(), result)
        local_after = [
            line
            for line in self.refs().splitlines()
            if not line.startswith("refs/heads/fm/replayed ")
        ]
        self.assertEqual(local_after, local_before.splitlines())
        self.assertEqual(self.git("rev-parse", "refs/heads/repair/parent").stdout.strip(), fixture["parent_tip"])
        self.assertEqual(self.git("rev-parse", "refs/heads/fm/child").stdout.strip(), fixture["child_head"])
        args = json.loads(log.read_text())
        self.assertEqual(args[:2], ["pr", "create"])
        self.assertIn("--base", args)
        self.assertEqual(args[args.index("--base") + 1], "main")
        self.assertEqual(args[args.index("--head") + 1], "fm/replayed")
        self.assertEqual(args[args.index("--repo") + 1], "example/firstmate")
        self.assertIn(original, args[args.index("--body") + 1])
        self.assertFalse(any(value == "--force" or value.startswith("+") for value in args))

    def test_publish_refuses_existing_remote_ref_without_overwrite(self):
        fixture = self.build_stack()
        remote = self.build_remote()
        subprocess.run(
            ["git", "-C", str(remote), "update-ref", "refs/heads/fm/replayed", fixture["base"]],
            check=True,
            env=self.env,
        )
        env, log = self.install_fake_gh()
        proc = self.replay(
            fixture,
            "--branch",
            "fm/replayed",
            "--publish",
            "--base",
            "main",
            "--original-pr",
            "https://github.com/example/firstmate/pull/7",
            "--pr-repo",
            "example/firstmate",
            env=env,
            check=False,
        )
        self.assertEqual(proc.returncode, 3)
        self.assertIn("never overwrites", proc.stderr)
        self.assertEqual(
            subprocess.run(
                ["git", "-C", str(remote), "rev-parse", "refs/heads/fm/replayed"],
                text=True,
                capture_output=True,
                env=self.env,
            ).stdout.strip(),
            fixture["base"],
        )
        self.assertFalse(log.exists())

    def test_publish_refuses_nonprotected_base_before_push(self):
        fixture = self.build_stack()
        remote = self.build_remote()
        remote_before = subprocess.run(
            ["git", "-C", str(remote), "for-each-ref", "--format=%(refname) %(objectname)"],
            text=True,
            capture_output=True,
            env=self.env,
        ).stdout
        env, log = self.install_fake_gh()
        proc = self.replay(
            fixture,
            "--branch",
            "fm/replayed",
            "--publish",
            "--base",
            "fm/child",
            "--original-pr",
            "https://github.com/example/firstmate/pull/7",
            "--pr-repo",
            "example/firstmate",
            env=env,
            check=False,
        )
        self.assertEqual(proc.returncode, 3)
        self.assertIn("protected main destination", proc.stderr)
        remote_after = subprocess.run(
            ["git", "-C", str(remote), "for-each-ref", "--format=%(refname) %(objectname)"],
            text=True,
            capture_output=True,
            env=self.env,
        ).stdout
        self.assertEqual(remote_before, remote_after)
        self.assertFalse(log.exists())


if __name__ == "__main__":
    unittest.main()
