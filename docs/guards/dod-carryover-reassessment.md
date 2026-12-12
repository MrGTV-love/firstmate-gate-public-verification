# Harm-Model Reassessment: Exact-Tree DoD Registry Review Carry-Over

Date: 2026-12-10
Scope: `bin/fm-dod-registry.py` (`record-outcome`, `verify-carryover`), `bin/fm-review-runner.py` (`--dod` standalone mode), and `bin/fm-pr-auto-review.py` (`try_dod_registry_carryover`).

## Harm Model

The PR auto-review gate exists to prevent an unreviewed, self-reviewed, contract-drifted, partial-diff, or evidence-lacking change from reaching `bin/fm-pr-merge.sh`.
Allowing a PR to carry over an earlier standalone `assess-done-and-grade` `PASS` without re-running the LLM reviewer would widen the gate if any of six bypasses were possible:

1. **Contract drift bypass:** Task `contract.md` or registered DoD contract changes by 1 byte after the standalone review, or post-review rulings arrive before PR open.
2. **Partial-diff / base-range bypass:** Standalone review diffed only `HEAD^..HEAD` on a multi-commit branch while the PR merges a wider `merge-base..HEAD` range.
3. **Forged or replayed receipt bypass:** A caller records `PASS` without a real `session-record.jsonl`, replays a `FAIL` report or another tree's `PASS`, or edits `review.md` / `session-record.jsonl` post-review.
4. **Cross-family independence bypass:** Standalone review runs with omitted `--author-families` or `verify-carryover` accepts an empty author-family list.
5. **Failed-criterion bypass:** Standalone report writes `VERDICT: PASS` while leaving a mandatory criterion `Failed`, `Unverified`, `Blocked`, or omitted.
6. **Standing-FAIL bypass:** A later `FAIL` on the same tree is ignored in favor of an earlier `PASS`.

## Preserved Gate Invariants

Carry-over is permitted only when every single invariant of the normal PR review path is independently re-verified at carry-over time:

- **Live contract re-hash:** `bin/fm-pr-auto-review.py` re-hashes the live task contract bytes on disk (refusing if unreadable or mismatched with `meta["contract"]` pin), refuses if any post-review task rulings exist, and `verify-carryover` re-hashes the registered contract (resolved repo-relatively in `--scope repo`) failing closed with `CONTRACT_DRIFT_UNREGISTERED` on 1-byte drift.
- **Exact merge-base & tree binding:** Standalone mode computes `git merge-base <base> <commit>` (refusing multi-commit branches with no base) and records `base_sha` and `surface_tree_sha`; `try_dod_registry_carryover` requires BOTH `base_sha == merge-base(pr_base, pr_head)` and `surface_tree_sha == head^{tree}`.
- **Cryptographic report & receipt binding:** `verify_isolated_pass_artifacts` re-hashes both `review.md` (`report_sha256`) and sibling `session-record.jsonl` (`skill_receipt_sha256`), verifies `VERDICT: PASS head=<target> ... VERDICT: PASS`, verifies the session record binds exact `contract_sha256` and target SHA, verifies a real `assess-done-and-grade` skill load and served-model match across `HARNESSES`, and `try_dod_registry_carryover` runs `verified_skill_receipt_sha256` and `dod_grades` before recording.
- **Mandatory criteria & cross-family independence:** Both `standalone_review` and `verify-carryover` require non-empty `--author-families`, enforce cross-family coverage, require every mandatory criterion graded `Passed`, and refuse on any standing `FAIL` (`CARRYOVER_STANDING_FAIL`).
- **Residual risk:** None beyond the existing normal PR review path; carry-over reuses the exact same isolated TMPDIR runner, read-only staging, skill receipt, and rubric verification, eliminating duplicate LLM spend without loosening any merge-gate guarantee.
