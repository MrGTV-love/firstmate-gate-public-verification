---
name: verify-vernant-dispatch
description: Model-check the Vernant Linear GRE <-> tasks-axi sync, Git server-side refs/claims/GRE-<id> atomic CAS lock, lease-expiry recovery, and rolling-main circuit breaker with TLA+/TLC. Load before changing dual-operator claim locking, lease recovery, tasks-axi closure rules, or fm-landing-loop.py red-main merge gating.
user-invocable: false
disable-model-invocation: false
metadata:
  internal: true
---

# Verify Vernant Dispatch, Claim CAS, and Red-Main Circuit Breaker

This skill model-checks the Wave B dispatch protocol connecting Linear `GRE`, `tasks-axi`, Git server-side `refs/claims/GRE-<id>` atomic compare-and-swap locking, lease-expiry recovery, and the rolling-`main` `ci-main-full` circuit breaker using TLC.
Read every TLC result with the pstack `/statechart` skill to view shortest counterexample traces in plain words or draw the reachable state chart when all invariants pass.

## Verified Invariants

Each invariant holds across every interleaving of two contending operators (`charles`, `scott`), worker death, lease expiry, and rolling-`main` CI transitions within the bounds below.

- **`NoDoubleActiveWorker`:** At most one operator holds an active worker for a given `GRE` issue at any time.
  Harm when broken: two operators spawn duplicate workers on the same issue, producing conflicting PRs and wasted tokens.
- **`NoForgottenClaim`:** While a `GRE` issue is `InProgress` or its `tasks-axi` row is `in_flight`, either `refs/claims/GRE-<id>` remains held for lease-expiry recovery or its PR is already merged.
  Harm when broken: a crashed worker leaves an issue stranded `InProgress` with no claim ref to trigger recovery.
- **`NoPrematureClose`:** Neither Linear `GRE` nor `tasks-axi` reaches `Done` until the forge confirms the PR is merged.
  Harm when broken: unmerged work disappears from the backlog as finished.
- **`NoAutonomousMergeOnRedMain`:** No ordinary PR merges autonomously while `ci-main-full` is `red`; only `main-repair` or `--repair-lane` PRs may land to restore green `main`.
  Harm when broken: new PRs pile onto a broken `main`, compounding multi-commit bisection failures.

## Coverage Record

Sync commit: `e71bed32e` (Firstmate `origin/main`).
Advance the sync commit only after confirming `VernantDispatch.tla` still matches the implementation at the new commit.

| Model Action | Target Code / Architecture Seam | Status |
| --- | --- | --- |
| `SyncLinearToTasks` | Linear `GRE` Ready to `tasks-axi` `queued` sync bridge (`data/vernant-build-process-20261208/architecture.md` Loop 2) | target design, synced at `e71bed32e` |
| `AcquireClaimCAS` | Git server-side zero-OID `git push --atomic origin <sha>:refs/claims/GRE-<id>` lock acquisition (`architecture.md` Loop 3) | target design, synced at `e71bed32e` |
| `RecoverExpiredClaim` | Lease expiry recovery via `git push --force-with-lease=refs/claims/GRE-<id>:<expected-sha>` before reverting Linear to `Ready` | target design, synced at `e71bed32e` |
| `AutonomousMerge` | `bin/fm-landing-loop.py` rolling-`main` `ci-main-full` circuit breaker + `bin/fm-pr-merge.sh` `--repair-lane` exemption | target design, synced at `e71bed32e` |
| `CloseAfterMerge` | `bin/fm-teardown.sh` + `bin/fm-tasks-axi.sh` single-operator merge-confirmed closure (atomic `refs/claims/GRE-<id>` ref release remains Wave B `target design`) | in code for single-operator closure (`bin/fm-tasks-axi.sh`, `bin/fm-teardown.sh`); Wave B claim ref release `target design`, synced at `e71bed32e` |

## Negative Mutation Variants

Each variant mutates one protocol guard and `check.sh --all` proves TLC catches the exact broken invariant:

| Config | Broken Guard | Violates |
| --- | --- | --- |
| `variants/broken-lock.cfg` | Replaces zero-OID atomic CAS push with non-atomic read-then-push on `refs/claims/GRE-<id>`. | `NoDoubleActiveWorker` |
| `variants/broken-red-main.cfg` | Removes the `ci-main-full` red-`main` merge freeze for ordinary PRs. | `NoAutonomousMergeOnRedMain` |
| `variants/premature-close.cfg` | Closes `tasks-axi` and Linear before forge merge confirmation. | `NoPrematureClose` |

## Scope and Bounds

- Two operators (`{"charles", "scott"}`), one `GRE` issue, and `MaxGen = 2` lease generations.
- Time is abstract: `LeaseExpires` models TTL expiration after worker death without wall-clock arithmetic.
- Left out: GitHub network retries (server-side `receive-pack` makes zero-OID push idempotent on contention), multi-issue dependency graphs, and human-only `captain-word` overrides.
- A pass covers this model at these bounds, not shell or Python line execution.

## Run It

```sh
.agents/skills/verify-vernant-dispatch/check.sh                     # target spec (all 4 invariants)
.agents/skills/verify-vernant-dispatch/check.sh variants/broken-lock.cfg
.agents/skills/verify-vernant-dispatch/check.sh --all               # target + all mutation proofs
```

Requires Java (`brew install openjdk` or `FM_TLA_JAVA`) and `tla2tools.jar` (`brew install --cask tla+-toolbox` or `FM_TLA2TOOLS_JAR`).

## Using It on a Change

1. Update the matching action in `VernantDispatch.tla` whenever code changes claim locking, lease recovery, closure gating, or red-`main` merge freezes.
2. Run `check.sh --all` and confirm the target passes all four invariants while every negative variant violates its declared invariant.
3. Read any violation with `/statechart` and replay the trace against the real code; if the code allows the trace, fix the code rather than weakening the invariant.
4. Update the coverage table and sync commit after verifying parity.
