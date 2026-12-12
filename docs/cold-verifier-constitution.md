# Cold Verifier Constitution

This constitution binds directly into `bin/fm-review-runner.py` as concrete rejection criteria for every isolated PR and standalone `assess-done-and-grade` review.
Every rule below is empirically mined from `63` verified on-disk public historical Firstmate and Vernant `VERDICT: FAIL` reports (from `84` public FAIL records across `40` PRs) recorded with explicit per-rule classifier regexes and verbatim blocking findings in `docs/cold-verifier-mining.json`, ranked by frequency times rework rounds, and counterfactually backtested against the 24-patch corpus in `docs/cold-verifier-backtest-corpus.json` (`docs/cold-verifier-backtest-receipt.json`, verified by `tests/fm-cold-verifier-constitution.test.sh`).
Generic engineering virtues do not belong here; mechanical harness checks stay in CI and scripts.

## Rank-Ordered Trade-Offs

- **CV-01 (Fail closed over narrow CI or guard speed):** Reject with `FAIL` any change that relaxes a guard, replaces an unconditional check with path filtering, caps dependency selection, or adds an allow-list carve-out unless a recorded harm-model reassessment justifies that exact widening.
  Empirical provenance (`14` FAIL hits across `12` PRs, `26` rework rounds): `firstmate#379`, `firstmate#609`, `firstmate#624`, `firstmate#628`, `firstmate#650`, `firstmate#680`.
- **CV-03 (Migrate or retire every active consumer before deleting a guard):** Reject with `FAIL` any deletion of an enforcement helper, isolation config, or safety gate while active callers, dispatch modes, or live-state records still rely on it.
  Empirical provenance (`7` FAIL hits across `6` PRs, `18` rework rounds): `firstmate#632`, `firstmate#680`, `firstmate#687`, `vernant#3693`, `vernant#3738`, `vernant#3739`.
- **CV-12 (Exact content-hash binding over convenience reuse):** Reject with `FAIL` any contract resolution, review carry-over, or waiver that reuses prior approval across a mutated contract (`CONTRACT_DRIFT_UNREGISTERED`), mutated locked test subtree (`TAMPERED_PROTECTED_TREE`), or unverified tree SHA.
  Empirical provenance (`3` FAIL hits across `3` PRs, `10` rework rounds): `firstmate#650`, `vernant#3694`, `vernant#3705`.
- **CV-08 (Explicit ownership and server-derived state over client convenience):** Reject with `FAIL` any read, download, corpus fetch, or mutation route that omits principal or resource ownership authorization or trusts client-supplied lifecycle status.
  Empirical provenance (`3` FAIL hits across `2` PRs, `6` rework rounds): `firstmate#379`, `vernant#3694`.
- **CV-04 (Loud halt over silent coercion or unconditional cleanup):** Reject with `FAIL` any ignored non-zero exit code on cleanup or retirement paths, swallowed error, or destructive removal lacking verified commit-custody or landing proof.
  Empirical provenance (`3` FAIL hits across `3` PRs, `4` rework rounds): `firstmate#379`, `vernant#3690`, `vernant#3692`.

## Explicit Banned Reflexes

- **CV-02 (No optional provenance or caller-supplied authority bypasses):** Reject with `FAIL` any code that skips provenance, independence, or protected-class verification when optional inputs are absent or allows a CLI flag to override authoritative live state.
  Empirical provenance (`9` FAIL hits across `9` PRs, `19` rework rounds): `firstmate#364`, `firstmate#379`, `firstmate#610`, `firstmate#663`, `firstmate#687`, `vernant#3690`.
- **CV-06 (No unverified half-wired producer/consumer seams):** Reject with `FAIL` any seam change where a producer writes a required artifact or resolves a repository scope that the downstream consumer omits staging, forwarding, or enforcing across the public CLI boundary.
  Empirical provenance (`5` FAIL hits across `5` PRs, `10` rework rounds): `firstmate#679`, `vernant#3690`, `vernant#3692`, `vernant#3694`, `vernant#3704`.
- **CV-05 (No unbound fallback binding across trust boundaries):** Reject with `FAIL` any fallback that matches a check run without binding the exact run identity, runs untrusted PR fork code inside a privileged job, or authorizes a symlink target without validating canonical containment of its discovery root.
  Empirical provenance (`3` FAIL hits across `3` PRs, `9` rework rounds): `firstmate#663`, `firstmate#679`, `vernant#3738`.
- **CV-09 (No accept-only, deselected, source-pinned, or sleep-gated tests):** Reject with `FAIL` newly added tests that still pass when the guarded invariant is broken, treat deselected or skipped mandatory assertions as passing, assert source-file bytes outside a linter check, or rely on fixed wall-clock sleeps.
  Empirical provenance (`3` FAIL hits across `2` PRs, `4` rework rounds): `firstmate#379`, `firstmate#624`.
- **CV-07 (No Bash 3.2, symlink, or wildcard-bind host hazards):** Reject with `FAIL` Bash 3.2 `set -u` empty-array expansions or heredoc-in-command-substitution hazards, trust-boundary file reads lacking `O_NOFOLLOW` regular-file validation, or local dev/test services bound to `0.0.0.0` instead of `127.0.0.1`.
  Empirical provenance (`2` FAIL hits across `1` PR, `2` rework rounds): `firstmate#659`.

## Epistemic Escalation Triggers

- **CV-11 (Never infer PASS from missing mandatory evidence):** Grade `Unverified` and return `INCOMPLETE` (mapped to `UNVERIFIED` in the DoD registry) whenever mandatory evidence due now is absent from the staged review pack rather than crediting author prose or unrun checks.
  Empirical provenance (`11` FAIL hits across `10` PRs, `25` rework rounds): `firstmate#364`, `firstmate#379`, `firstmate#606`, `firstmate#650`, `firstmate#659`, `vernant#3594`.
- **CV-10 (Halt on spec/test contradiction, unsigned inference, or scope expansion):** Escalate with `BLOCKED` or `SPEC_CONFLICT` rather than guessing whenever locked specs contradict locked tests, an `[INFERRED]` requirement lacks Principal sign-off, or a fix widens the registered DoD contract.
  Empirical provenance (`4` FAIL hits across `4` PRs, `10` rework rounds): `firstmate#364`, `firstmate#379`, `vernant#3594`, `vernant#3704`.

## Reviewer Citation & Override Governance

- Cite every triggered rule ID (`CV-01` through `CV-12`) in your `review.md` findings whenever a rule drives a `FAIL`, `BLOCKED`, or `INCOMPLETE` verdict.
- Every human override of a Cold Verifier rejection must record a non-empty `override_reason` via `bin/fm-dod-registry.py record-outcome --override-reason` or `bin/fm-review-record.py captain-word --override-reason`, which requires an existing exact-head `FAIL` review and automatically serializes an immutable `fm-regression-fixture.v1` fixture for ongoing constitution calibration.
