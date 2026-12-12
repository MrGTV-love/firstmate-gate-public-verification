---
name: ship-landing
description: Load before selecting, executing, supervising, or reviewing a task's delivery path, when a ship reports a PR or ready branch, when deciding or monitoring landing, and before task cleanup.
user-invocable: false
metadata:
  internal: true
---

# Ship landing

For PR-based ship tasks, the ready signal is `done [at=<epoch>]: PR <url>` immediately after opening a non-draft PR; a lane that deliberately holds a draft declares a wait instead, and `bin/fm-pr-check.sh` refuses to arm merge monitoring on a draft.
`bin/fm-pr-ready-reconcile.sh` registers the ready signal from `bin/fm-crew-state.sh <id> --ready-pr`.
If registration is refused, clear the named reason and let the next retry register it, or run `bin/fm-pr-check.sh <id> <PR url>` by hand.
With `config/pr-degraded-watch` present, the armed merge poll also wakes the supervisor once when the ready PR/MR later degrades (failing check, failed head pipeline, merge-train drop) so the worker can be steered to fix it; [`docs/configuration.md`](../../../docs/configuration.md#degraded-pr-watch-configpr-degraded-watch) owns the rule.
On a failed PR Gate run, invoke `bin/fm-ci-rerun.py --run-id <run-id>` (which reruns `--failed` once on the same SHA ONLY for attempt-1 exit `30` `CI_OUTAGE` and refuses exit `10`/`20` or attempt `>= 2`, without pushing a new commit or triggering a re-review).
`bin/fm-dod-lib.sh` owns the named-head gate on that ready signal: a ship `done:` whose named head exists only in the worker's disposable copy is not ready (`bin/fm-crew-state.sh` reports blocked, `bin/fm-pr-check.sh` refuses to register, and a secondmate does not publish that done upstream).
Of those readers only `bin/fm-pr-check.sh` fetches the copy's remotes before it decides; register the PR before steering if a remote refresh is needed.
A refusal that says it could not refresh a remote decided on the last-known refs, so retry it once that remote is reachable.
Otherwise that blocked reading is the gate working, not a stuck worker, so steer the worker on the commit the refusal names rather than waiting.
A direct-PR worker pushes that commit to its PR branch, and a local-only worker commits it on its ship branch.
Tell the captain the PR's full `https://...` URL copied from the worker's ready line or the task's `pr=` metadata and a concise outcome summary.
A captain instruction to merge is explicit authority; `yolo` (green, in-scope PRs only) and the standing merge rule in AGENTS.md section 7 are the standing routine merge authority.
`bin/fm-pr-merge.sh` enforces commit/run-derived author-group coverage or the captain's recorded live-head merge words through `bin/fm-review-record.py`, whose header owns the rule and its harm-model rationale.
For the next action on a registered PR, use `bin/fm-pr-auto-review.py`, whose header owns the decision from review evidence to guarded merge.
An accepted independent PASS is a landing input, not a request for a new review or for the captain's approval.
`bin/fm-pr-auto-review.py state <id>` reads the current state and `events <id>` the history (nothing is written to the task's status log), and [Automatic review and merge](../../../docs/configuration.md#automatic-review-and-merge-configreview-runner) owns the review runner setting and every state.
A `fail` or `held:` reading carries a report path or reason for the task's owner, and a merge the pass refuses is retried on the next pass.
For any custom `state/<id>.check.sh` you write yourself, keep it an ordinary single-link mode-`0700` file, print one line only when firstmate should wake, print nothing otherwise, never sit silent and CPU-idle for `FM_CHECK_TIMEOUT` (the watcher stops such a check and treats that pass as unknown), then bind its current bytes with `bin/fm-check-register.sh <id>` before the watcher may execute it.
Retire a custom check only through `bin/fm-check-unregister.sh <id>` (or `bin/fm-teardown.sh` for a spawned task); never hand-compose an `rm` with `$STATE`/`$ID`.

A PR behind its base still merges when its required checks are green at its exact head, its independent PASS verifies, and GitHub reports it conflict-free; [`fm-pr-merge.sh`](../../../bin/fm-pr-merge.sh)'s header owns the rule, and main's CI after the merge owns the combined tree.

Tear down a ship task only after landing is confirmed, except for the attended recorded-bundle preservation route owned by [`fm-teardown.sh`](../../../bin/fm-teardown.sh)'s header.
A teardown refusal for uncommitted or unlanded work is a stop-and-investigate result, never an obstacle to bypass.
Never force teardown without explicit discard authority; follow [`fm-teardown.sh`](../../../bin/fm-teardown.sh)'s captain-words discard contract.
After successful teardown, record completion, retain only the configured recent Done history, and re-evaluate queued work whose blockers and time gates have cleared.
A `check: merge landed:` wake that ends in the `taskless` tag (an authority tag such as `away` may precede it) names no task: Main's landing home landed its own Firstmate repair PR without a task record, under the taskless landing in [`fm-pr-merge.sh`](../../../bin/fm-pr-merge.sh)'s header.
Report the merged URL as a routine outcome; claim no lease and run no teardown, completion record, or backlog close for it.

A secondmate is persistent and an empty queue is healthy.
Retire one only on an explicit captain or main-firstmate decision, after loading `secondmate-provisioning`; its home must contain no work under way, and forced discard still requires explicit captain authority.

### PR ready, landing, and teardown

Load `ship-landing` when a ship reports a PR or ready branch, when deciding or monitoring landing, and before task cleanup.

## Firstmate train landing order

Main owns one landing order for this installation's Firstmate publication target, including PRs prepared in repair or secondmate homes.
Before running trains, record their PR URLs, exact heads, dependencies, and intended landing order in Main's durable task notes.
Preparation, review, and CI may run for several trains in parallel; only landing is serial.
Do not insert an unrelated ready PR ahead of an in-flight train without replanning that order and revalidating any affected train.
Other homes, including a standalone repair clone, hand Main the ready PR and its existing review evidence.
Main spawns a landing-record task, reuses qualifying evidence, obtains only missing coverage, lands with `bin/fm-pr-merge.sh <landing-task> <pr-url>`, and tears the task down normally.
When recording an external verdict, name every source-home author model in `bin/fm-review-record.py review --author-groups`.
`bin/fm-pr-merge.sh` owns the mechanical home-routing and landing-lock rules in its header; a routing refusal is a handoff to Main, not a reason to merge directly at the forge.
A single ready PR with no train uses the same Main merge path without creating a train.
The live merge checks, exact-head review (or a PASS carried across a clean base update), and merge authority remain prerequisites, not consequences of a place in the order.

## Delivery path rigor and review coverage

All remote-backed ship tasks use the 4-stage `direct-PR` delivery pipeline, while local repositories with no remote use `local-only`.
Guard designs still run the fast pre-code different-family check on `case-plan.json` and `design.md` before coding, then deliver through the same 4-stage `direct-PR` path.
Firstmate never selects or grants `yolo` on its own: a `direct-PR` PR merges autonomously only when a current explicit captain instruction or the project registry entry already authorizes `yolo`, and otherwise waits for the standing merge rule or captain approval.

The four stages are:

1. **Stage 1 - Build and pre-push fast gate (single worktree).**
   Before pushing, grep all callers and tests for any changed contract, signature, key, or message string so fail-fast CI is never used as a one-test-at-a-time finder.
   Run `bin/fm-prepush-check.sh` and only the touched test scripts via `bin/fm-test-run.sh` (never broad local sweeps), then push and open a non-draft PR (`<= 40` lines in the body) immediately.
2. **Stage 2 - Parallel PR CI and read-only cross-family review.**
   Launch read-only cross-family review immediately on PR open in parallel with PR CI, never waiting for CI to turn green first (`bin/fm-review-record.py`'s header owns the family rule, including the [mixed-family relaxation](../../../docs/configuration.md#mixed-family-prs)).
   After a `FAIL`, re-review follows [the rubric's scoped delta-closure rules](../../../docs/review-rubric.md) (check only prior open finding IDs plus the incremental fix diff).
   On a failed PR Gate run, invoke `bin/fm-ci-rerun.py --run-id <run-id>` (which reruns `--failed` once on the same SHA ONLY for attempt-1 exit `30` `CI_OUTAGE` and refuses exit `10`/`20` or attempt `>= 2`, without pushing a new commit or triggering a re-review).
3. **Stage 3 - Atomic merge on green.**
   Merge via `bin/fm-pr-merge.sh` once required CI checks are green and an exact-head qualifying `PASS` is recorded.
4. **Stage 4 - Teardown and parallel throughput.**
   Tear down landed copies promptly and fan out independent work across parallel worktrees instead of sitting idle on one PR's CI timer.

Never hold work for a manual clean verdict, stack serial manual reviews, or infer authority for one from security, architecture, or risk alone.
A separate review or audit is allowed only when the captain explicitly requests that deliverable or the authorized task is a knowledge-only review; one named question remains scoped to that question.
The path's worker, automated gates, and captain approval remain authoritative:

- **direct-PR** has the worker verify locally with `bin/fm-prepush-check.sh` and touched tests, push, and open a non-draft PR immediately, then runs parallel CI and cross-family review before landing via `bin/fm-pr-merge.sh`.
- **local-only** has the worker stop with a clean ready branch, then waits for the configured merge authority before firstmate uses the guarded fast-forward merge path.
