# CPU pass pool

The CPU pass pool is one host-wide budget for CPU-heavy test bursts.
A test script, a parallel test worker, a lint root, or a load test takes a pass before it runs and returns it when it ends.
When every pass is held, the next burst waits for one instead of adding to the run queue, and starts by itself when a holder ends.

Burst passes count CPU workers, not agents.
Interactive agents, lanes and sessions never take a pass.

This page owns the cross-repository protocol.
`bin/fm-cpu-pass.sh` is its reference implementation; the [`bin/fm-cpu-pass.py` header](../bin/fm-cpu-pass.py) owns command behavior, while `bin/fm-cpu-pass.sh --help` lists subcommands and each subcommand's `--help` lists its options.

## Why file locks

The pool uses Python's standard-library `fcntl.flock` over one lock file per pass, not GNU parallel's `sem`.
A kernel file lock is released when its last owning descriptor closes, including on `SIGKILL`.
Only the pool owner and a guard process it starts before the command retain slot descriptors; commands and their exec children never inherit them, so surviving worker descendants cannot hold a master's reservation after its command ends.
Ordinary termination signals keep that owner until its command exits, and the guard keeps the passes until the command process itself is gone even if the owner is killed with `SIGKILL`, so killing only the owner never frees a pass for a second worker; descendants that outlive the command hold nothing.
The guard exists, and has said it is ready, before the command does, so no moment exists in which a command runs and nothing but its starter holds the passes.
The command writes its own pid into the pipe the guard reads, between fork and exec, so the guard knows the command whatever happens to the owner or to the command's descriptors afterwards.
A guard that cannot be started, or dies before it is ready, returns the passes and the command runs without one, said once (rule 7).
The pool has no stale slot state to repair; `sem` keeps its own bookkeeping that must notice dead holders.
A token directory (rule 6) is a private temporary directory that its holder, or the holder's guard, removes when the command ends; a holder killed together with its guard leaves only that empty directory in the temporary directory.
`python3` is already a runtime dependency of Firstmate's runner and of the Python projects that will join the pool, so the pool adds no new install, while `sem` would add Perl-based GNU parallel and its citation prompt to every host and CI image.
Any language with `flock` can join the protocol below without calling a Firstmate script.

## Protocol

Every participant on a host follows these rules, so one pool is shared by every Firstmate home, worktree, and repository of the same user.

1. **Directory:** `FM_CPU_POOL_DIR` when set, else `$HOME/.cache/fm-cpu-pool`, created with mode `0700` and owned by the user.
2. **Size:** the host's logical CPU count (`os.cpu_count()`, which is `hw.ncpu` on macOS), with no environment override.
   Load average does not shrink the pool: it includes interactive sessions that never take passes, so a load-based gate would hold tests back indefinitely on a host whose baseline load comes from idle sessions.
3. **Passes:** pass `i` is an exclusive, non-blocking `flock` on `slot-<i>.lock` for `i` in `0..size-1`.
   The pool owner alone holds the close-on-exec slot descriptors until its direct command exits; descendants do not inherit reservation ownership.
   A holder may write one line into each slot it holds, `pid=<pid> passes=<k> since=<epoch> label=<text>`, for status display.
   Firstmate publishes that record as each slot is acquired, including while a request is still collecting passes.
4. **Turnstile:** a request first takes an exclusive `flock` on `turnstile.lock`, then collects slots until it holds all it asked for, keeping the slots it already holds, then releases the turnstile.
   Only the turnstile holder collects, so two multi-pass requests cannot deadlock and a large request is not starved by small ones.
   Both locks are polled with backoff; a request queues and never fails for lack of a pass.
5. **Count:** a request asks for exactly as many passes as the CPU-bound workers it will run (one for one test script, `W` for `pytest -n W`).
   Callers read `size` and use that same positive count for their workers and reservation; a count below one or above the pool size is a usage error and never starts work.
   This validation also applies to nested and degraded execution; without Python, oversized counts are refused when the host CPU count can be read using `sysctl` or `getconf`.
   `bin/fm-duration.py gate --passes N` follows the same rule (below one, above the pool size, or above a positive inherited count exits 125 and runs nothing), and a fresh gate takes the N passes it asks for.
6. **Nested work:** a holder exports `FM_CPU_PASS_HELD=<k>` to the work it runs.
   A participant that finds `FM_CPU_PASS_HELD` set runs without taking another pass, because taking another could deadlock a full pool.
   With a positive inherited count, nested work never runs more concurrent CPU-bound workers than that count; a caller needing parallel nested work reserves enough passes before starting the outer work.
   Firstmate's reference holder also exports `FM_CPU_PASS_TOKENS`, a private directory that is a mini pool of that many tokens: a participant that starts a CPU-bound worker under a positive count leases the worker's passes from those tokens and waits while sibling work holds them, so workers started by independent descendants, such as two runners started by one test script, together never exceed the count.
   The leased worker gets a token directory of exactly the leased count, so every level of nesting stays within what the outermost holder took.
   A same-key nested request, whose slot belongs to an ancestor, leases its tokens like any other: the slot exemption never makes CPU work free.
   A holder that exports only the marker (an outside participant, or a hand-set marker) cannot be leased from and is trusted; a participant that runs several nested workers at once then gives each its share of the count, the count divided by the workers and rounded down, never the whole count.
   An explicit pass request above a positive inherited count is a usage error; the [`fm-test-run.sh` header](../bin/fm-test-run.sh) owns the runner's concurrency-reduction behavior.
   The marker must be a nonnegative decimal integer in both Python and no-Python execution; a malformed marker is a usage error, while `0` denotes degraded work with no reservation or concurrency limit.
7. **Degrade, never block:** a participant that cannot use the pool (no `flock`, no pool directory, a foreign-owned directory) runs its work without a pass and says so once.
   Degradation notices use `--log-fd` (default stderr), separate from the work's stdout, including when Python is unavailable.
   A nested participant that cannot lease from its holder's tokens (no file locks, no Python) degrades the same way: it runs under the inherited marker and says so once, never with a traceback and never silently.
   The pool governs throughput; it is not a safety boundary, and a broken pool must not stop every test on the host.
8. **Waiting stays outside work bounds:** take passes before starting any per-test or per-worker timeout, so time spent queued never counts toward that timeout.
   A caller's own overall budget, such as a harness command limit, still includes the wait.

## Calling it

From a shell, with Firstmate's `bin/` reachable:

```sh
workers=$(bin/fm-cpu-pass.sh size)
bin/fm-cpu-pass.sh run --passes "$workers" --label "my-suite" -- pytest -n "$workers"
bin/fm-cpu-pass.sh status
bin/fm-cpu-pass.sh size
```

A repository that cannot assume a Firstmate checkout implements the protocol directly with its language's `flock`, as rules 1-8 describe.
The [`bin/fm-test-run.sh` header](../bin/fm-test-run.sh) owns Firstmate's runner integration.

Firstmate's own heavy entry points take passes outside their timing and bounds; each script's header owns the details:

- `bin/fm-test-run.sh` takes one per executed script, and one for a whole `--check-coverage` scan.
- `bin/fm-duration.py run test.<key>`, the route the generated worker instructions name for an individual suite, takes one together with its per-key slot, before its clock.
- `bin/fm-lint.sh` takes one per cold ShellCheck root, one for the changed-root dependency scan and one for the backend-purity audit.
- `bin/fm-test-isolation-proof.sh` takes min(`--jobs`, candidates, pool size) for its whole run; its header owns how it counts and records concurrency.
- `.github/workflows/ci.yml` routes the long single-worker stock-bash tests (fleet snapshot view, bearings snapshot), the two guard-lint scans and the stock-Bash parse sweep through `bin/fm-cpu-pass.sh run`, so they are named in the runner machine's holder list.
- The pool's own concurrency proofs (`tests/fm-cpu-pass-concurrency.py`) run up to three CPU-bound processes at once, so CI runs them as their own job under `bin/fm-cpu-pass.sh run --passes 3`, and the fixture refuses a smaller held reservation.

A command that takes a per-key slot through `fm-duration.py gate` or `run` takes its pass in the same acquisition and waits holding neither ([configuration.md](configuration.md#test-slots-per-key-fm_test_key_slots)); inside a pass whose holder exported tokens it leases tokens in the same acquisition instead, so a process that took its slot through `gate` or `run` never waits for a pass or a lease while it holds that slot.
Waiting for a pass or a slot is by capacity alone: no elapsed time admits a waiter.

## Phase 1 cutover

This change delivers the Firstmate side of Phase 1: the pool, `fm-test-run.sh` wiring, the cross-repository contract, and the measurement recipe.
Phase 1 completes only when the Vernant participant lands as a separate Vernant-repository change, tracked as backlog item `vernant-cpu-pass-pool-participation`, alongside this Firstmate change.

## Judging the pool

`bin/fm-load-report.sh` records host load and reads pipeline agent durations; its [engine header](../bin/fm-load-report.py) owns the sample format and command behavior, while this recipe owns the measurement window and acceptance criteria.

1. Only once Phase 1 is complete, note the time with `date +%s` and start one recorder per host: `nohup bin/fm-proc-budget.sh -- bin/fm-load-report.sh watch --interval 60 >/dev/null 2>&1 &`.
2. After 24 to 48 hours of normal fleet work, run `bin/fm-proc-budget.sh -- bin/fm-load-report.sh report --since <that epoch>`.
3. Read its two verdicts: `load_within_2x_cpus` (1-minute load p95 at or under twice the CPU count) and `converged_within_2_fix_rounds` (the fixed first ten pipeline runs that reached review and were created after the recorded cutover epoch, ordered by creation time then run id, completed successfully with at most two review-fix rounds and none hit a timeout).
   Failed and cancelled cohort members count as not converged.
   The convergence verdict is pending (`null` in JSON, `pending` in text) until ten review-reaching runs exist and every pending or running run that sorts at or before the tenth member is terminal, including runs that have not reached review yet.
   Once those earlier runs are terminal, cohort membership and the true or false verdict are fixed; later-created runs do not change them.
   Its list of timeout-class run errors should be empty.
4. Stop the recorder when the window closes.
5. Compare per-purpose agent durations over a week and aggregate wall time with the pre-Phase-1 baseline; aggregate wall time must not worsen, review-fix time should be about 25 minutes, and post-merge defects must not rise.
   Neither report verdict measures post-merge defects or makes the before/after comparison automatically.
