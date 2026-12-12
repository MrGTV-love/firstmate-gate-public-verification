# Firstmate portable test shards

`bin/fm-test-run.sh` owns portable lane composition and execution.
`tests/manifests/weight-hints.tsv` owns the managed duration hint tables (`portable-parallel`, `portable-serial`, `portable-family-parallel`, and `real-herdr`), and `tests/manifests/families/*.tests` (plus optional `*.paths`) own per-family test membership and declarative path triggers so concurrent PRs adding tests in different families edit separate files and do not escalate to the full matrix.
Feature PRs must not hand-edit `tests/manifests/weight-hints.tsv` or append chronological per-PR prose to this document: new suites pack at the default weight until `bin/fm-refresh-test-hints.sh` (scheduled nightly via `.github/workflows/refresh-test-hints.yml`) regenerates the hints file from green `main` CI timing artifacts, with refresh provenance kept in the refresh commit or artifact rather than appended prose.
An exception is a script that joins the portable parallel lanes, which needs its own `portable-parallel` row as [Parallel lanes](#parallel-lanes) describes.
`bin/fm-test-isolation-proof.sh` owns the proven-isolated candidate set.

## Verification inputs

Balance hints come from serial runs of the real lanes on `ubuntu-latest`.
The concurrent isolation proof in [fm-test-isolation-proof.md](fm-test-isolation-proof.md) establishes concurrency safety, not serial CI duration.
Local timings are not interchangeable with CI timings: platform and machine load can affect each script differently and change their relative weights.
Hint values and sample sources in this document are dated records; read current values from `tests/manifests/weight-hints.tsv`, because a later refresh replaces them without rewriting these records.

The serial hints were refreshed on 2026-10-13 from the successful per-suite records in the behavior timing aggregates of three main runs: [38309507694](https://github.com/MrGTV-love/firstmate/actions/runs/38309507694), [38310126183](https://github.com/MrGTV-love/firstmate/actions/runs/38310126183), and [38312847224](https://github.com/MrGTV-love/firstmate/actions/runs/38312847224).
Retain the slowest successful sample per current serial member, including larger earlier measurements below; exclude failed or unfinished scripts.
Until the 2026-10-24 refresh, the split supervision-host member used its independently measured 413717 ms baseline rather than the obsolete combined suite's 877426 ms sample.
The triage split's initial calibration is described in [Portable serial CI shards](#portable-serial-ci-shards).

The 2026-10-24 refresh replaces the hints of the 304 serial members that the three newest green main runs measured with the slowest successful (`exit=0`) `duration_ms` per script in their `fm-test-timing-portable-serial-*` artifacts: [40121540044](https://github.com/MrGTV-love/firstmate/actions/runs/40121540044), [40121241146](https://github.com/MrGTV-love/firstmate/actions/runs/40121241146), and [40106598762](https://github.com/MrGTV-love/firstmate/actions/runs/40106598762).
All 304 completed successfully in all three runs, including `tests/fm-jev-guard-producer.test.sh`, which had run at the default weight, and `tests/fm-work-progress.test.sh`, whose PR #182 hint of 131276 ms this refresh replaces.
The five `tests/fm-dsh-*` members joined with PR #182 after those runs, so they keep that PR's hints and provenance, recorded below.
The three `tests/fm-retired-jev-shell-*` members joined with the Jev shell-gate retirement after those runs, so they keep that change's hints and provenance, recorded below; the corpus then had 312 serial members.
Two of the 304 keep a value other than their main maximum: the native-Windows-only `tests/fm-pi-windows-shell-invocation.test.sh` keeps its separate 5121 ms measurement, because the portable shards only record its capability skip, and `tests/fm-control-relaunch-backends.test.sh` is adjusted because its main samples predate its omp `adopt` cases, as [Split watch-triage-waits and control-relaunch](#split-watch-triage-waits-and-control-relaunch) records.
Against the base table at `bdb380d0`, 172 hints rose, 130 fell, and 9 stayed (the five DeepSeek members, the three Jev shell-gate retirement members, and the Windows member), and `fm-jev-guard-producer` gained its first hint.
Later statements in this document about individual earlier hints, local samples, retained maxima, and supplemental measurements are history; the table no longer carries those values.
The serial hints then summed to 23467593 ms, against 24388617 ms at that base, and main's twenty-one shards modeled at `serial_max_ms` 1117705 against the unchanged 1200000 ms target, with `serial_unhinted=0`.

The 2026-10-21 refresh reweights the serial hints from the slowest successful `duration_ms` per script in the `fm-test-timing-portable-serial-*` artifacts of three pull-request runs on the 26.04 image: [39639146109](https://github.com/MrGTV-love/firstmate/actions/runs/39639146109), [39645969594](https://github.com/MrGTV-love/firstmate/actions/runs/39645969594), and [39656115805](https://github.com/MrGTV-love/firstmate/actions/runs/39656115805).
`ubuntu-latest` moved to 26.04 between the 2026-10-13 measurement and these runs, and unchanged suites grew by between 1.26x and 4.81x: teardown 787194 to 1404727 ms, watch-triage-waits 1026519 to 1433371 ms, control-relaunch 884225 to 1318470 ms, remote-secondmate-lifecycle 564382 to 898093 ms, omp-harness 625895 to 791063 ms, session-start 437462 to 654059 ms, open-loops 204038 to 550435 ms, control-reassociate 98757 to 347235 ms, and project-capacity 56739 to 273100 ms.
The stale table modelled every serial shard at 19.3 minutes while shards 2, 3, and 7 actually took 29.7 to 30.3 minutes in [run 39656115805](https://github.com/MrGTV-love/firstmate/actions/runs/39656115805), because it packed another 5 to 11 minutes of work behind three suites that each now cost 20 to 24 minutes; the modelled serial total moves from 290.1 to 390.0 minutes, which is the 280 hinted members plus the four that still run at the default weight.
A stale table is what makes the packing guard pass while a real shard overruns, so this refresh reuses successful samples only and excludes the failed or unfinished scripts, exactly as the procedure above requires.
The corpus grows from fifteen to eighteen serial shards, which packs the slowest shard at 23.9 minutes.
The per-shard packing check below then refused eighteen and nineteen shards, because one shard packed 1282762 ms and 1202486 ms of several scripts behind a 898093 ms largest suite, so the corpus moves to twenty serial shards, the fewest that pass.
The packing target stays at 1200000 ms, and the 60-minute job timeout is unchanged.
On 2026-10-24 the four unhinted `tests/fm-retired-jev-write-*.test.sh` retirement suites, packed at the 45000 ms default weight, join main's twenty-one serial shards, which still pass `--check-coverage` (`serial_shards=21 serial_unhinted=10 serial_max_ms=1155486`); the packing target and job timeout are unchanged.
They were left at the default because the change that added them read the refcheck guard as forbidding retired ids in the hint table; that guard masks a file which names the retirement test's path before matching the retired id, so the [2026-10-26 refresh](#refresh-every-hint-from-three-green-main-runs) measured and hinted them.
On 2026-10-27 the unhinted `tests/fm-retired-persistent-cd-guard.test.sh` retirement suite and `tests/fm-home-writes.test.sh` behavioral suite, each packed at the 45000 ms default weight until a green CI run measures it, joined the twenty-one serial shards then, which passed `--check-coverage` (`serial_shards=21 serial_unhinted=5 serial_max_ms=1193769`); the [2026-10-28 refresh](#refresh-the-hints-and-shard-count) measured both and moved the lane to twenty-four shards.
On 2026-11-28 after `#469` and `#473` brought `main` to 365 serial members summing 30080793 ms (339 hinted plus 26 unhinted at 45000 ms), twenty-five shards failed `--check-coverage` (serial shard 1 packed 1203012 ms against the 1200000 ms target, with -80793 ms of lane slack), and twenty-six left 1119207 ms of lane slack, below the one 1200000 ms target the [shard-count rule](#portable-serial-ci-shards) requires.
The lane therefore moved to twenty-seven shards, the fewest that pass `--check-coverage` (`serial_shards=27 serial_unhinted=26 serial_max_ms=1114460 serial_budget_ms=1200000`) and keep at least one target of lane slack (2319207 ms); the packing target and job timeout are unchanged, and `PORTABLE_SERIAL_SHARDS` in `bin/fm-test-run.sh`, the `shard` matrix in `.github/workflows/ci.yml`, and the required-check list in `CONTRIBUTING.md` all name twenty-seven.
The unhinted `tests/fm-control-rerecord-slot.test.sh` behavioral suite then joined at the 45000 ms default weight until a green CI run measures it: the 366 serial members sum to 30125793 ms (339 hinted plus 27 at 45000 ms), and twenty-seven shards still pass `--check-coverage` with the rerecord suite on serial shard 2 (`serial=366 serial_shards=27 serial_unhinted=27 serial_max_ms=1116092 serial_budget_ms=1200000`), leaving 2274207 ms of lane slack (27 x 1200000 - 30125793), at least one target.
The guard checks each shard on its own: it refuses a shard whose packed sum is above the target and above that shard's own largest script.
So a shard that holds one indivisible script alone may exceed the target, and no other shard may borrow that size; `serial_indivisible_ms` reports the largest single script.
`tests/fm-watch-triage-waits.test.sh` and `tests/fm-control-relaunch.test.sh` were the two remaining indivisible members and are now five and three independently runnable groups, as [Split watch-triage-waits and control-relaunch](#split-watch-triage-waits-and-control-relaunch) describes.
The parallel lanes pass `--jobs 3`, the `PORTABLE_PARALLEL_JOBS` count, because their members all come from the proven-isolated set.
The recorded four-way proof of that set in [fm-test-isolation-proof.md](fm-test-isolation-proof.md) ran on a macOS host, where `tests/fm-pi-primary-types.test.sh` gate-skipped and `tests/fm-pr-merge.test.sh` failed, so those two members are not yet proven to pass concurrently.
The first three-wide run on the 26.04 image is [run 39757092565](https://github.com/MrGTV-love/firstmate/actions/runs/39757092565) of PR #198 at head `2f5fd300`: all 30 jobs passed, the workflow finished in 23 minutes, and the two parallel jobs took 20 and 13 minutes against 33 and 28 minutes when they ran serially in [run 39709903843](https://github.com/MrGTV-love/firstmate/actions/runs/39709903843) at head `12a9cef0`, before either job passed `--jobs`; both members the macOS proof missed exited zero there (`fm-pr-merge` in 907277 ms, `fm-pi-primary-types` in 4187 ms, no gate skip), which is one sample beside a proof rather than a replacement for it.
The same run's `portable-serial-4of20` job, which holds `tests/fm-remote-secondmate-lifecycle-e2e.test.sh`, passed ([job 119751733879](https://github.com/MrGTV-love/firstmate/actions/runs/39757092565/job/119751733879)), and the cause of that suite's growth on the 26.04 image is still unproven.
The proven-isolation admission accepts or refuses an explicit `--jobs` on these lanes like any other selection, and `tests/fm-ci-workflow.test.sh` holds the workflow to `PORTABLE_PARALLEL_JOBS`.
`--check-coverage` bounds the modeled makespan packed into the effective bin count, so the parallel jobs have a packing bound beside their 60-minute job timeouts.
The makespan model packs the lane's hinted work into `min(PORTABLE_PARALLEL_JOBS, PORTABLE_PARALLEL_EFFECTIVE_JOBS)` bins, and `--check-coverage` reports that count as `parallel_effective_jobs`.
From 2026-10-24 the parallel hints are each script's measured wall at three abreast and the effective count equals the job count, so the model packs the real slots without applying a second contention factor; before that the hints were serial-era samples and the effective count was two.
Run 40121241146 shows why the change was needed: lane 1's measured three-abreast work summed 3453612 ms against 1864205 ms of serial-era hints, 1.85 times in aggregate with per-script ratios from 1.28 to 2.30, and the two-bin model under-predicted that lane's 1231 s wall by 24 percent, while packing the measured wall into three slots models the memberships that ran at 1209767 ms and 779131 ms, each about 1.7 percent under its 1231 s and 793 s wall.
The guard compares the modeled makespan with the 1200000 ms budget; in that run the model read about 1.7 percent below measured wall time, and since the [2026-10-26 refresh](#refresh-every-hint-from-three-green-main-runs) it reads 0.997 to 1.030 times the recorded lane wall.
So 1200000 ms bounds a real lane near 20 minutes.
The lane 1 membership that ran modeled at 1209767 ms, just above that budget, which is why two scripts moved to lane 2; that rebalanced lane 1 then modeled at 1117958 ms, set by `tests/fm-pr-merge.test.sh` alone.
After the [fm-pr-merge split](#split-the-fm-pr-merge-suite), lane 1 modeled at 941010 ms, set by `tests/fm-test-run.test.sh` alone.
Since the [fm-lint split](#split-the-fm-lint-suite), 5 of the 32 parallel hints were apportioned (`tests/fm-pr-merge.test.sh` and the four fm-lint groups) and the other 27 were measured; the [2026-10-26 refresh](#refresh-every-hint-from-three-green-main-runs) replaced all five apportioned values with measurements, so all 32 were measured; the parallel lanes then held 31 of those measured hints because one lane 2 suite was deleted with its guard.
In the 2026-10-26 two-lane layout, lane 1 was `tests/fm-test-run.test.sh`, `tests/fm-lint.test.sh`, `tests/fm-captain-hold-lifecycle.test.sh`, `tests/fm-pr-merge.test.sh`, `tests/fm-captain-hold-archive.test.sh`, `tests/fm-backend-herdr.test.sh`, `tests/fm-arm-pretool-check.test.sh`, `tests/fm-brief.test.sh`, `tests/fm-grok-harness.test.sh`, `tests/fm-send-strict.test.sh`, `tests/fm-pi-primary-types.test.sh`, and `tests/fm-supervision-instructions.test.sh`; [Parallel lanes](#parallel-lanes) owns current membership.
That lane's three-bin packing modeled at 1030514 ms and lane 2's at 1023089 ms, so `--check-coverage` then reported a `parallel_makespan_ms` of 1030514 ms, which `tests/fm-test-run.test.sh` did not set alone.
The model read slightly high rather than low: replaying each refresh run's own per-script durations through that membership gave a lane makespan of 991414, 1027567, and 958965 ms, against the 1141598, 1138429, and 1149828 ms that lane 1 actually took with the previous membership.
A concurrent run starts its scripts in the `--list-scheduled` order, which is the order the makespan model packs.

The earlier shared hint tables were refreshed on 2026-09-30 from five Ubuntu CI runs: [36583881812](https://github.com/kunchenguid/firstmate/actions/runs/36583881812), [36658498535](https://github.com/kunchenguid/firstmate/actions/runs/36658498535), [36663947738](https://github.com/kunchenguid/firstmate/actions/runs/36663947738), [36664663190](https://github.com/kunchenguid/firstmate/actions/runs/36664663190), and [36669175457](https://github.com/kunchenguid/firstmate/actions/runs/36669175457).
Use the slowest successful `duration_ms` per script across their uploaded portable timing artifacts and completed `FM_TEST_END` log markers, with the two version/platform exceptions below.
All artifact records were cross-checked against the corresponding job's markers.
This covers all 24 parallel and 201 serial members; an existing live-capability skip is a portable-runner measurement, not a timing claim for the unavailable live integration.
Observed maxima provide conservative packing weights, not an upper bound on future durations.

The earlier 2026-09-17 serial baseline covered all 176 serial scripts at refresh time, using successful per-script records in the `fm-test-timing-portable-serial-*` artifacts of the complete green [run 35279383618](https://github.com/kunchenguid/firstmate/actions/runs/35279383618) and the available completed shards of [run 35282466441](https://github.com/kunchenguid/firstmate/actions/runs/35282466441), retaining the slower successful sample where both existed.
The 2026-09-30 refresh supersedes those shared entries.

Two serial-5 jobs were cancelled at their 30-minute cap and uploaded no artifact.
Their completed log markers supplement the complete runs, but a cancelled job's wall time is only a lower bound and its unfinished or never-started scripts have no completed sample.
A failed script's duration is excluded even when its lane uploaded an artifact.
Three supplemental hints come from completed successful shards of the partial [run 37654991238](https://github.com/MrGTV-love/firstmate/actions/runs/37654991238) on 2026-10-07: `tests/fm-session-launch-policy-inherit.test.sh` measured 16144 ms on shard 4, `tests/fm-session-launch-policy-receipt.test.sh` measured 2166 ms on shard 9, and `tests/fm-session-launch-policy.test.sh` measured 229671 ms on shard 7.
All three shard summaries report `failed=0`, and each measured row reports `exit=0` and `gate_skip=false`.
`tests/fm-review-record.test.sh` has a serial hint of 7000 ms that is a conservative local macOS arm64 sample, not a CI measurement: three successful direct runs on 2026-10-27 UTC measured 6815, 6623, and 6656 ms; replace it with completed healthy CI measurements when available.
`tests/fm-slack-deadline.test.sh` has a serial hint of 198406 ms that is a local macOS arm64 sample, not a CI measurement: the slower of the two successful registered runs on 2026-11-01 UTC that [the Slack watch verification record](verification/slack-watch.md#scheduling-delay-and-hung-requests) holds, because no CI serial shard has run the new suite yet; replace it with completed healthy CI measurements when available.
`tests/fm-duration.test.sh` has a serial hint of 7990 ms that is a local macOS arm64 sample, not a CI measurement: one successful `bin/fm-test-run.sh --jobs 2` invocation on 2026-10-13 UTC (`exit=0`, `gate_skip=false`), because no CI serial shard has run the new suite yet; replace it with completed healthy CI measurements when available.
`tests/fm-jev-guard.test.sh` now uses a conservative 475590 ms local macOS arm64 sample from its complete frozen-source run on 2026-10-17, including all final pass markers, because real three-try deadline regressions outgrew its former 70429 ms CI hint.
This is not an Ubuntu measurement; replace it with successful completed CI samples when available.
The five real-Treehouse hints are estimates, not CI measurements, set when the real-Treehouse cases moved into the `real-treehouse` family (expected gate skip `optional-binary`) on 2026-11-26.
`tests/fm-spawn-pool-base-freshen.test.sh` and `tests/fm-spawn-real-treehouse.test.sh` split the former file's measured 114254 ms hint from the [2026-10-28 refresh](#refresh-the-hints-and-shard-count) into 57254 and 57000 ms.
`tests/fm-spawn-acquisition-real-treehouse.test.sh` (15000 ms), `tests/fm-control-relaunch-real-treehouse.test.sh` (5000 ms), and `tests/fm-teardown-pool-real-treehouse.test.sh` (3000 ms) are estimates with no measurement behind them; the files the cases left keep their hints.
The one local observation is that the change's test step measured `tests/fm-spawn-real-treehouse.test.sh` at about 958 s on a heavily loaded host; that is not a hint source.
Replace all five from the first completed healthy CI measurements.
The three `rerecord-slot` serial suites, `tests/fm-control-rerecord-slot.test.sh`, `tests/fm-control-rerecord-slot-hardening.test.sh`, and `tests/fm-control-rerecord-slot-controls.test.sh`, each first carried a 60000 ms hint with no recorded measurement.
These [family-parallel](#portable-family-parallel-lane) scripts first had no `portable-family-parallel` row in `tests/manifests/weight-hints.tsv`, so they packed at their `portable-serial` estimates with no recorded measurement: `tests/fm-teardown-by-path.test.sh`, `tests/fm-teardown-by-path-edge.test.sh`, and `tests/fm-teardown-by-path-audit.test.sh` at 120000 ms each, `tests/fm-teardown-copy-closeout.test.sh` at 60000 ms, `tests/fm-guard-readiness.test.sh` and `tests/fm-guard-readiness-review.test.sh` at 10000 ms each, and `tests/fm-guard-readiness-merge.test.sh` at 15000 ms.
`tests/fm-test-run-moved-treehouse.test.sh` also first had no `portable-family-parallel` or `portable-serial` row, so it packed in family-parallel at the 45000 ms default while carrying an unmeasured 15000 ms `portable-parallel` estimate.
`tests/fm-task-inbox-dedup.test.sh`, a `watcher-wake-lock` family member, first carried a 15000 ms estimate with no recorded measurement in both its `portable-serial` and `portable-family-parallel` rows.
`tests/fm-open-loops-nm-activity.test.sh`, a `pr-forge` family member, first carried a 15000 ms estimate with no recorded measurement in its `portable-family-parallel` row.
The new `tests/fm-omp-wake-restore-live-e2e.test.sh` hint is its successful 51 ms record from portable serial shard 3 of [run 37663635202](https://github.com/MrGTV-love/firstmate/actions/runs/37663635202) on 2026-10-07.
That shard completed with zero failures; the live test took its opt-in capability skip, so this hint models ordinary portable CI gate evaluation, not live wake-recovery runtime.
The Jev native guard hints come from successful portable gate evaluations in [run 38679288718](https://github.com/MrGTV-love/firstmate/actions/runs/38679288718), attempt 1: the `pull_request` event records head `2b6268384a91da03d02631250a4e3154f5d2ef4d` and base `3dac70173544419de0d828dbaab4e205008495b1`, and checkout tested merge `a278da0cd2732a7b130055510dfe4fcea8b579a2`.
`tests/fm-jev-guard-claude-live-e2e.test.sh` measured 368 ms on serial shard 12 ([artifact 11948070157](https://github.com/MrGTV-love/firstmate/actions/runs/38679288718/artifacts/11948070157)) with the prompt-submitting opt-in unset; `tests/fm-jev-guard-omp-live-e2e.test.sh` measured 293 ms on serial shard 8 ([artifact 11948210706](https://github.com/MrGTV-love/firstmate/actions/runs/38679288718/artifacts/11948210706)) with omp absent.
Both records have `exit=0` and `gate_skip=true`; they model portable gate evaluation only, not native guard runtime, and failed suite measurements from that run are excluded.
The five DeepSeek harness hints come from the `fm-test-timing-portable-serial-*` artifacts of PR #182 [run 40041940730](https://github.com/MrGTV-love/firstmate/actions/runs/40041940730) on 2026-10-24 UTC, one successful (`exit=0`) sample each: `tests/fm-dsh-primary.test.sh` 11641 ms on shard 3, `tests/fm-dsh-harness.test.sh` 34127 ms on shard 6, `tests/fm-dsh-spawn.test.sh` 50994 ms on shard 8, `tests/fm-dsh-primary-live-e2e.test.sh` 652 ms on shard 18, and `tests/fm-dsh-live-e2e.test.sh` 542 ms on shard 20.
The two live records have `gate_skip=true`, so they model portable gate evaluation only, not live DeepSeek runtime.
At the 45000 ms default weight these five members packed portable serial shard 3 of the merge with main `07e31643` to 1205150 ms, above the 1200000 ms target; with their measured hints the guard passes at twenty shards.
The 2026-10-24 refresh uses the `fm-test-timing-portable-serial-*` artifacts of PR #182 [run 40076853741](https://github.com/MrGTV-love/firstmate/actions/runs/40076853741), which tested this branch merged with main `e09bbd84`; every record used has `exit=0`.
It raises the five DeepSeek hints to that run's slower samples: `fm-dsh-spawn` 50994 to 75500 ms, `fm-dsh-harness` 34127 to 35536 ms, `fm-dsh-primary` 11641 to 12226 ms, `fm-dsh-primary-live-e2e` 652 to 696 ms, and `fm-dsh-live-e2e` 542 to 619 ms; the two live records have `gate_skip=true`.
It also measured the eleven serial members that main's own 2026-10-24 refresh first hinted from run 40063531528, as [Split watch-triage-waits and control-relaunch](#split-watch-triage-waits-and-control-relaunch) records, and each of the eleven carries the slower of the two runs' successful samples.
This run's sample is the slower for nine: `fm-slack-watch` 705493 ms, `fm-spawn-model-pin` 37381 ms, `fm-model-picker-shadow-spawn` 27101 ms, `fm-slack-secret-scan` 21837 ms, `fm-model-picker-shadow` 11619 ms, `fm-guard-audit-closure` 10550 ms, `fm-slack-intake-unchanged` 4544 ms, `fm-guard-telemetry` 3737 ms, and `tests/fm-retired-jev-posttool-advisory.test.sh` 1320 ms; main's is the slower for `fm-guard-lint` 4609 ms and `fm-guard-refcheck` 1329 ms.
The retirement test's hint names only that test's path, which `bin/fm-guard-refcheck.sh` masks before it matches the retired guard id, so the table can carry it.
At the default weight, main's then-new `tests/fm-work-progress.test.sh` packed shard 3 of that merge to 1200539 ms at twenty shards, and with these measurements twenty shards packed shard 3 at 1220539 ms, so that merge first moved the corpus to twenty-one serial shards.
`tests/fm-work-progress.test.sh` is now part of this branch and carries its measured 131276 ms hint from the same run (serial shard 13, `exit=0`, `gate_skip=false`).
`tests/fm-jev-guard-producer.test.sh` was deleted; its replacements, the five result-delivery retirement tests listed in `docs/guards/retired.json`, also have no record in that run and were then the serial members left at the default weight (`serial_unhinted=5`) until the [2026-10-26 refresh](#refresh-every-hint-from-three-green-main-runs) hinted every portable serial member.
On the current base `cced6181`, which carries main's PR #234 suite splits and main's 2026-10-24 hint refresh, the coverage guard with these hints refuses twenty shards (`portable serial shard 1 of 20 packs 1221333ms above the 1200000ms target and beyond its own largest script (917727ms), so the excess is packing`) and passes twenty-one (`FM_TEST_COVERAGE ok`, `serial_shards=21`, `serial_max_ms=1163290`), so twenty-one is the fewest serial shards that pass; without the `fm-work-progress` hint twenty shards also fail, with shard 1 at 1217076 ms.
That run also recorded 114 hinted members above their hints; this refresh did not raise them, and the [2026-10-26 refresh](#refresh-every-hint-from-three-green-main-runs) refreshed every hint that had a successful sample.
The 2026-10-08 merge-integration refresh uses successful per-script `FM_TEST_END` markers from [run 37821346234](https://github.com/MrGTV-love/firstmate/actions/runs/37821346234). It adds the newly merged serial members that completed successfully and refreshes existing members whose successful measurements grew by more than 30 seconds; other established weights remain conservative historical maxima. Failed invocations of the capacity, watcher-ledger, teardown, and runner suites are excluded, even though their jobs completed and uploaded artifacts.
The 2026-10-10 refresh uses the slowest successful (`exit=0`) `FM_TEST_END` marker per script from the portable serial jobs of [run 38082072235](https://github.com/MrGTV-love/firstmate/actions/runs/38082072235) (PR, 19c0b75c), [run 38086081689](https://github.com/MrGTV-love/firstmate/actions/runs/38086081689) (PR, 75d4c9d5), and green main [run 38082583435](https://github.com/MrGTV-love/firstmate/actions/runs/38082583435) (97389b41).
Run 38086081689's serial 11 was cancelled at its 30-minute cap because the stale omp-harness and teardown hints packed both suites into that shard.
It refreshes the members whose successful measurement grew by more than 30 seconds: contributions, control-relaunch, idle-session-reap, omp-harness, open-loops, pi-watch-extension, proc-budget, procevent, session-start, teardown, wake-queue, watch-idle-reap, and watch-open-loops.
It adds the twelve unhinted serial members that completed successfully: claude-nested-home-live-e2e, contributions-read-saved, fleet-snapshot-contribution-cleanup, fleet-snapshot-fleet-cost, fleet-snapshot-rolling-window, jev-guard, omp-fallback-chain-live-e2e, omp-reboot-live-e2e, omp-task-session-live-e2e, orphan-safety, pi-watch-loader-live, and spawn-claude-start-confirm.
The failed wake-queue invocation of run 38082072235 and the cancelled shard's unfinished backend-zellij invocation are excluded; other weights are unchanged.
The former combined watch-triage suite exceeded the 1200000 ms packing target; its execution lists are now independently runnable signal/delivery and stale/wait groups, described below.
The runner and workflow matrix then used fifteen serial shards with the unchanged packing target and execution timeouts.
The capacity suite's 56263 ms hint is the successful Ubuntu `FM_TEST_END` baseline from upstream [run 37739997864, serial shard 9](https://github.com/kunchenguid/firstmate/actions/runs/37739997864/job/113188261544). It is not a measurement of this integration repair: the local repaired run passed the live-worker teardown but later failed the next spawn's existing backlog-read bound, so its duration is excluded.
In particular, run 36664663190's serial 5 finished in 22m15s with an assertion failure, not a timeout; treating that as a healthy whole-lane sample would hide the failure.
Collect successful per-script measurements for every member before calculating a split.

The former combined `tests/fm-supervision-host.test.sh` measured 789123 ms in run 36669175457 after the merged [host runtime fix](https://github.com/kunchenguid/firstmate/pull/6179), and subsequently grew beyond the packing target.
It is now two independently runnable serial members: `tests/fm-supervision-host.test.sh` owns report, dispatch, drain, and host-loop cases; `tests/fm-supervision-host-hook.test.sh` owns the real Claude re-arm integration, including successor delivery and takeover cases whose names do not mention Claude.
Both source `tests/fm-supervision-host-helpers.sh`, which initializes and cleans a separate fixture environment for each invocation.
Both execution lists run each case through the same existing registered-home process cleanup before starting the next; EXIT uses that cleanup too. This prevents live fake sessions and watcher cycles from earlier cases loading later ones, while preserving every within-case restart, takeover, and failure assertion.
The split host group's 413717 ms hint and host+hook group's 70651 ms hint are successful Ubuntu CI measurements from run 37821346234, replacing the historical host-only interval estimate and local Darwin hook measurement. These measure the actual independently runnable groups after per-case cleanup, not a subtraction from a combined suite.
The merged combined suite's completed 1328905 ms invocation in [run 37787876056](https://github.com/MrGTV-love/firstmate/actions/runs/37787876056/job/113347216521) exceeded the 1200000 ms packing target; the job subsequently hit its unchanged 30-minute limit. Splitting the execution lists and releasing each case's registered live fixtures addresses the indivisible work and accumulating fixture load rather than raising that limit.
The split-group CI samples supersede the earlier unhealthy local full-host attempts, whose durations remain excluded. `--check-coverage` still requires every packed shard estimate to fit the 1200000 ms packing target unless that shard holds one script alone; passing that model does not prove healthy new-head job runtime.
The native-Windows-only `tests/fm-pi-windows-shell-invocation.test.sh` retains its separate 5121 ms measurement from 2026-09-06T21:02Z instead of a portable capability skip.
The 2026-10-28 Antigravity primary tests carry provisional serial hints - 45000 ms for `tests/fm-agy-primary.test.sh` and the 75 ms live-guard skip for `tests/fm-agy-primary-live-e2e.test.sh` - until the next CI refresh replaces them with Ubuntu timing-artifact maxima.
The session-start hint retains its pre-optimization maximum until CI measures the shorter fixture-only home-summary bound; do not discount a local speedup from CI packing weights.

## Parallel lanes

The portable parallel lanes are packed deterministically from the current `portable-parallel` hints in [`tests/manifests/weight-hints.tsv`](../tests/manifests/weight-hints.tsv), so refreshed timings rebalance the shards without an engine edit.
The runner labels the group containing the Pi typecheck as shard 1, whose CI job installs the test's Pi and TypeScript prerequisites.
The runner contract suite is split into groups that share `tests/fm-test-run-helpers.sh`.
`tests/fm-test-run.test.sh` remains proven isolated but runs in the portable serial lane, where `PORTABLE_SERIAL_ONLY_TEST` in `bin/fm-test-run.sh` placed the unsplit suite when its measured duration exceeded the parallel budget; no parallel lane refreshes it, so it keeps only its serial hint.
The other six groups are in no family manifest, so they are `unclassified`: no `--jobs` admission accepts them, and they run one at a time in the [portable serial lane](#portable-serial-remainder), as the unsplit suite did.
Their serial hints are the `--jobs 3` family-parallel samples from [run 47704576235](https://github.com/MrGTV-love/firstmate/actions/runs/47704576235), where they first ran, until the serial lane measures them.
Read the derived packing estimates with that runner's `--check-coverage`; its header and `--help` own the output fields and the selection-specific `--list-scheduled` weight rules.
The largest individual hint sets a lower bound on the estimated duration of any split, regardless of how evenly the remaining work is assigned.
The CI cap follows the timeout tiers in [Timeouts](#timeouts) below.

`--check-coverage` refuses a parallel member that has no `portable-parallel` hint and an imbalance of more than five percent between the smallest and largest lane totals, so a hints-only PR on the fast gate meets the same contract as full CI.
The missing-hint refusal applies to portable parallel members, and a missing or malformed hints file also refuses coverage.
A new unmeasured serial test needs no timing sample first: it packs at the [default weight](#portable-serial-ci-shards) within the serial missing-hint percentage.
If repacking cannot fit the timing hints, review the measured outlier or add a shard rather than increasing the packing budget.
`test_parallel_hint_contracts_fail_closed` in [`tests/fm-test-manifests.test.sh`](../tests/fm-test-manifests.test.sh) and `test_portable_parallel_lanes_stay_duration_balanced` in [`tests/fm-test-run-parallel-lanes.test.sh`](../tests/fm-test-run-parallel-lanes.test.sh) are the regressions.
The scheduling regressions check that `--list-scheduled` preserves the selected membership for the same hints, that execution follows that schedule, and that other selections keep serial-weight scheduling.
These checks do not detect a script outgrowing an existing hint or establish measured job headroom.
`bin/fm-refresh-test-hints.sh` refreshes these rows from `--jobs 3` samples only, by the procedure in [Portable serial CI shards](#portable-serial-ci-shards).
These lanes run three abreast, so a concurrent artifact records each script's wall time under contention rather than its own cost.
From 2026-10-24 the table stores that measured wall directly and `PORTABLE_PARALLEL_EFFECTIVE_JOBS` equals the job count, so the model packs three effective bins and applies no second contention factor.
The earlier serial-era samples with two effective bins were retired because they under-predicted a real lane by 24 percent (run 40121241146); the 2026-10-22 refresh below is history.

All 31 parallel hints were refreshed on 2026-10-26 from three green main runs, the [refresh section](#refresh-every-hint-from-three-green-main-runs) below owns the procedure and the evidence, and every value was then a measured three-abreast wall: the 27 that were already measured, one of which left the lanes when its suite was deleted, and the five the [fm-lint split](#split-the-fm-lint-suite) had apportioned.
Before that, 29 hints came from the concurrent `--jobs 3` artifacts of [run 40121241146](https://github.com/MrGTV-love/firstmate/actions/runs/40121241146), where 28 were that run's measured three-abreast wall `duration_ms` for the script and the `tests/fm-pr-merge.test.sh` hint was apportioned from its measured wall by case share after the [split](#split-the-fm-pr-merge-suite).
In that run the two lanes took 1231 s and 793 s, and the measured hints modeled those memberships at 1209767 ms and 779131 ms; the rebalanced lane 1 then modeled at 1117958 ms.
That refresh was one sample per script, not the slowest of several green runs that the procedure above asks for, so it under-covered run-to-run variance and a script that ran fast in that run was under-hinted until the 2026-10-26 refresh.

History: three parallel hints were refreshed earlier on 2026-10-24 from the concurrent `--jobs 3` artifacts of [run 40063531528](https://github.com/MrGTV-love/firstmate/actions/runs/40063531528): `tests/fm-pr-merge.test.sh`, `tests/fm-test-run.test.sh`, and `tests/fm-lint.test.sh` each carried that run's `duration_ms` divided by the observed 1.728 inflation, and the lane membership moved one script each way to restore the five percent balance, as [Split watch-triage-waits and control-relaunch](#split-watch-triage-waits-and-control-relaunch) records.
History: the other 26 parallel hints were refreshed on 2026-10-22 from one run: the `fm-test-timing-portable-parallel-*` artifacts of [run 39709903843](https://github.com/MrGTV-love/firstmate/actions/runs/39709903843) at head `12a9cef0`, where both parallel jobs ran their scripts serially, before either passed `--jobs`.
Each of those hints was that run's successful `duration_ms` for the script, and the lane sums of that run's membership were 2008808 ms and 1677716 ms (33.5 and 28.0 minutes).
That table assumed serial-era durations were the right unit because the model then applied its own contention factor; run 40121241146 retired that assumption.
Against the 2026-10-17 table below, `tests/fm-captain-hold-keyed-answers.test.sh` fell from 257148 ms to 185475 ms, `tests/fm-composer-lib.test.sh` from 218757 ms to 192576 ms, and `tests/fm-pi-primary-types.test.sh` from 5993 ms to 2395 ms.
The other 26 hints rose, among them `tests/fm-lint.test.sh` from 737853 ms to 758806 ms and `tests/fm-test-run.test.sh` from 304481 ms to 444553 ms.

The parallel hints were first refreshed on 2026-10-17 from the `fm-test-timing-portable-parallel-*` artifacts of eight green main runs: [38904559722](https://github.com/MrGTV-love/firstmate/actions/runs/38904559722), [38957463780](https://github.com/MrGTV-love/firstmate/actions/runs/38957463780), [38979006411](https://github.com/MrGTV-love/firstmate/actions/runs/38979006411), [38979776735](https://github.com/MrGTV-love/firstmate/actions/runs/38979776735), [38990827989](https://github.com/MrGTV-love/firstmate/actions/runs/38990827989), [39001838488](https://github.com/MrGTV-love/firstmate/actions/runs/39001838488), [39010291930](https://github.com/MrGTV-love/firstmate/actions/runs/39010291930), [39013019461](https://github.com/MrGTV-love/firstmate/actions/runs/39013019461).
Each retained member then carried its slowest successful (`exit=0`, `gate_skip=false`) `duration_ms` across those runs.
The 2026-10-22 refresh above replaced every hint from that table, so these values are history and not the provenance of the current hints.
The 2026-10-17 refresh moved `tests/fm-lint.test.sh` from 252498 ms to 737853 ms, `tests/fm-composer-lib.test.sh` from 9521 ms to 218757 ms, and `tests/fm-test-run.test.sh` from 156781 ms to 304481 ms.
Stale hints of that size made the two lanes look balanced while one carried over 1.2 times the other's real work.
The six captain-hold group hints of that table were not slowest-run samples because the groups did not exist in those runs.

## Captain-hold groups

The former combined `tests/fm-captain-hold-lifecycle.test.sh` measured between 773304 ms and 1259266 ms in those eight runs against a 343658 ms hint.
No lane packing could place a single 21-minute member beside the other shard-2 members inside a 30-minute job.
Its cases now run exactly once across six independently runnable files, each under about 5 minutes of measured CI work:

| File | Area |
|---|---|
| `tests/fm-captain-hold-lifecycle.test.sh` | holds, origins, inventories, the completion gate, recorded answers, deferral, project freezes, and the secondmate parent channel |
| `tests/fm-captain-hold-sweep.test.sh` | the finished-board sweep and bound captain keys at the sweep |
| `tests/fm-captain-hold-keyed-answers.test.sh` | the keyed-answer intake, default and done releases, and replay after interruption |
| `tests/fm-captain-hold-reconcile.test.sh` | reconcile requests, verified closes, operational-key closes, legacy identities, and record divergence |
| `tests/fm-captain-hold-cleanup.test.sh` | cleanup of captain-held rows, relocated backlogs, merge entrypoints, and the beads backend |
| `tests/fm-captain-hold-archive.test.sh` | the done-archive lookup, the archive-setting reader, and its refusals |

All six source the unchanged definitions and fixture setup in `tests/fm-captain-hold-lifecycle-helpers.sh`; each invocation has its own temporary root, registered cleanup, and final process inspection, so the final `ok -` line appears once per file.
A helper used by one group lives beside that group's cases, and a helper used by several lives in the shared file.
Selecting one case by name still works in the file that owns it.
`tests/fm-test-run-splits.test.sh`, in `test_captain_hold_groups_share_helper_changed_selection`, requires every group to be independently selectable and a change to the shared helpers to select all six.
The six files stay in the proven-isolated set and the parallel lanes; `bin/fm-test-isolation-proof.sh` lists them and [fm-test-isolation-proof.md](fm-test-isolation-proof.md) records the concurrent proof.

The first group hints (143236, 173175, 199013, 247202, 257148, and 264427 ms) came from the timestamped case completions in the job log of [run 39006546434](https://github.com/MrGTV-love/firstmate/actions/runs/39006546434), attempt 2, where the combined file finished in 1284127 ms.
Successive timestamp differences between `ok -` reports assign every interval to its case, and the 31.7 s final cleanup interval is shared across the groups in proportion to their case time.
This replayed observed CI work and was not a measurement of independently launched groups.
The 2026-10-22 refresh above replaced those six hints with the groups' own timing artifacts.

Five cases run their independent matrix cells at once through `run_cells_in_parallel`, the way the retry matrix already did: the origin-first matrix, and the keyed-release cases for interrupted releases, completed releases, repeated answers, and legacy releases.
Each cell builds its own homes under unique names, and a failing cell fails the case with the tail of its log.
No case body, assertion, or `ok -` line was shortened or removed.

## Teardown groups

The former combined `tests/fm-teardown.test.sh` was an indivisible member: serial shard 2 of [run 39838628417](https://github.com/MrGTV-love/firstmate/actions/runs/39838628417) held it alone, its script time was 1587660 ms, and that job finished 26 minutes 49 seconds after the workflow started against the 1200000 ms packing target.
Its 338 cases first ran exactly once across three independently runnable files:

| File | Area |
|---|---|
| `tests/fm-teardown.test.sh` | the landed-work proof and refusal matrix: fork and local-only landing, squash-merge and PR-head proofs, content fallback, task archives, pipeline-input ties, PR-check head records, dirty-worktree diagnostics, legacy records, and index-lock recovery |
| `tests/fm-teardown-pool.test.sh` | pool slots, leases, custody, and returns: reservation before cleanup, proved landing after a wait, return-pending records across a refusal, reassigned and enclosing slots, reassociated and prior copies, nested slots, and subordinate cleanup custody |
| `tests/fm-teardown-cleanup.test.sh` | post-close cleanup: the bounded process reap, foreign and held copies with the closeout driver, Docker stacks with their retained records, Herdr projection journals, and secondmate delivery and retirement |

`tests/fm-teardown-cleanup.test.sh` later split into itself plus `tests/fm-teardown-closeout.test.sh`, `tests/fm-teardown-docker.test.sh`, and `tests/fm-teardown-retained.test.sh`, and `tests/fm-teardown-pool.test.sh` into itself plus `tests/fm-teardown-pool-nested.test.sh`; `tests/fm-teardown-copy-closeout.test.sh` then took cases from both the Docker and the pool-nested files, so the areas in the last two rows now span those files.
The record-less `--copy` teardown is a later area of its own, in `tests/fm-teardown-by-path.test.sh`, `tests/fm-teardown-by-path-edge.test.sh`, and `tests/fm-teardown-by-path-audit.test.sh`; the later real-Treehouse skipped-row case is in `tests/fm-teardown-pool-real-treehouse.test.sh`, in the `real-treehouse` family, not `pr-forge`.
On 2026-11-29 after green run [46237307460](https://github.com/MrGTV-love/firstmate/actions/runs/46237307460) showed `fm-open-loops.test.sh` (25.2m), `fm-teardown.test.sh` (24.2m), `fm-teardown-closeout.test.sh` (23.1m), `fm-watch-triage-waits-declared.test.sh` (20.6m), and `fm-teardown-pool.test.sh` (13.9m) dominating the `portable-family-parallel` critical path, those five monoliths split further (`fm-teardown` into 5 files under 1,000 lines with `tests/fm-teardown-bundle-helpers.sh`, `fm-teardown-closeout` into 3 files under 900 lines with `kept_tree` moved to `tests/fm-teardown-helpers.sh`, `fm-teardown-pool` into 3 files under 950 lines, `fm-open-loops` into 6 files with Blocks 2 through 8 in five `<850`-line sibling files, and `fm-watch-triage-waits-declared` into itself plus `tests/fm-watch-triage-waits-wedge.test.sh`), and `make_case()` in `tests/fm-teardown-helpers.sh` now caches one template repo and static fakebin per test invocation (measured 33% faster across 8 representative teardown cases locally without discounting CI packing weights, whose hints are apportioned from run 46237307460 by line or case share pending the next green CI timing aggregate).
`tests/fm-control-rerecord-slot.test.sh` (2,668 lines from `#442`, above the 1,000-line target that `bin/fm-test-size-guard.sh` reports on) is split into itself (core lifecycle and recovery cases), `tests/fm-control-rerecord-slot-controls.test.sh` (control-surface, audit, and scope-check cases), and `tests/fm-control-rerecord-slot-hardening.test.sh` (hardening, refusal, and signal-rollback cases), each under 1,000 lines, with the shared fixtures, helpers, and bash signal-order probe in `tests/fm-control-rerecord-slot-helpers.sh`.
Each row of the teardown table above now names an area that spans its file and every file split from it.

Every group file sources `tests/fm-teardown-helpers.sh`, the three by-path files through `tests/fm-teardown-by-path-helpers.sh` and the two bundle files through `tests/fm-teardown-bundle-helpers.sh`, each of which adds its own files' fixtures; the shared helper owns every other fixture and assertion helper plus the working tree's temporary root, the birth-identity fixture registry, and the EXIT cleanup.
Each invocation owns its temporary root, its registered cleanup, and its own process inspection, so the final `ok -` line appears once per file.
Every case still builds and tears down its own sandbox through `make_case`, and selecting one case by name still works in the file that owns it.
`bin/fm-test-isolation-proof.sh` lists `fm-teardown`, `fm-teardown-pool`, `fm-teardown-cleanup`, and `fm-teardown-real-treehouse` beside the landing and lock-race reason, which keeps them out of the mixed PORTABLE pool.
The group files run concurrently with the rest of the admitted `pr-forge` family, both in a local `--family pr-forge` run at an admitted job count and in the [portable family-parallel lane](#portable-family-parallel-lane), and [fm-test-isolation-proof.md](fm-test-isolation-proof.md#pr-forge-admitted) records the 2026-10-22 proof of that membership.
`tests/fm-test-run-splits.test.sh` holds the partition: `test_teardown_groups_register_each_case_once` judges the group files by the partition rules in the comment above `partition_problems` there and pins no case total, so adding a test needs no edit there, and `test_teardown_groups_share_helper_and_stay_selectable` requires each group to be independently selectable, a change to the shared helper or to the `tests/git-lock-helpers.sh` it sources to select its pr-forge family, and that family to keep every group.

On the pre-rebase 332-case inventory, the intact suite and the three groups reported the same 335 `ok -` lines and no failures in a local Ubuntu 26.04 container, which is the behavior-parity evidence for the split.
The rebase then added upstream's `test_closeout_refusal_reports_tail_and_preserves_complete_output`, taken verbatim into `tests/fm-teardown-cleanup.test.sh`, which makes the inventory 333; the 2026-10-22 pr-forge isolation proof ran all three group files to exit 0 on that 333-case head.
PR #210 then added `test_squash_pushed_missing_subject_match_ignores_hash_boundary` to `tests/fm-teardown.test.sh`, which makes the inventory 334.
The 2026-10-23 caller-CWD landed-proof fix added `test_landed_proof_ignores_unresolvable_git_directory_in_cwd` and `test_shared_project_lock_path_ignores_unresolvable_git_directory_in_cwd`, which makes the inventory 336.
The DeepSeek harness change then added `test_teardown_retires_the_dsh_launch_state` to `tests/fm-teardown-cleanup.test.sh`, which makes the inventory 337.
The automatic PR-ready registration change then added `test_teardown_removes_pr_ready_refusal_marker` to `tests/fm-teardown.test.sh`, which makes the inventory 338.
The graft-output scratch change then added `test_graft_output_alone_does_not_hold_a_foreign_copy` and `test_graft_output_is_not_preserved_from_a_released_own_nested_copy` to `tests/fm-teardown-cleanup.test.sh`, which makes the inventory 340.
The own-archive confinement change then added `test_task_archives_keep_links_to_other_refs` to `tests/fm-teardown.test.sh`, which makes the inventory 341.

The group hints are the groups' own measured times in the `fm-test-timing-portable-serial-*` artifacts of [run 39881107550](https://github.com/MrGTV-love/firstmate/actions/runs/39881107550): `fm-teardown` 307312 ms, `fm-teardown-pool` 333924 ms, and `fm-teardown-cleanup` 917727 ms, summing to 1558963 ms against the former combined 1587660 ms.
That run replaced the first apportioned estimates (272355, 439235, and 876070 ms), which had divided the combined CI measurement by local container times.
`tests/fm-teardown-*` packed into three shards instead of one indivisible member: shard 17 summed 1181211 ms, shard 4 1199945 ms, and shard 15 860782 ms, and every packed shard stayed inside the 1200000 ms target at the unchanged twenty shards.
The worst pool then moved to `fm-watch-triage-waits`, which held serial shard 1 alone at a 1433371 ms hint and measured 1410975 ms of script time; that job finished in 23 minutes 55 seconds, against the 26 minutes 49 seconds the old teardown shard took in run 39838628417.
The workflow finished in 31 minutes 39 seconds, down from that earlier run's 35 minutes 40 seconds; serial shards 1, 2, and 4 started seven to eight minutes late in the queued run, so the pool bound is the waits job and the workflow's extra minutes are runner queueing rather than work.

The hint table also carries the run 39838628417 measurements that grew by more than 30 seconds - `fm-pr-check-security` (342666 to 420272 ms), `fm-control-relaunch` (1318470 to 1358153 ms), and `fm-spawn-compact-adviser-disable-remote` (294998 to 352918 ms) - plus four measured but previously unhinted serial members: `fm-api-key-guard-lib` (3850), `fm-copy-sweep` (207702), `fm-friction-ledger` (2020), and `fm-jev-guard-audit` (1281 ms).
Both sets are successful per-script `duration_ms` records from that run's `fm-test-timing-portable-serial-*` artifacts.
The serial lane still passes `--check-coverage` at the unchanged twenty shards. The two members that then held the floor are split in [Split watch-triage-waits and control-relaunch](#split-watch-triage-waits-and-control-relaunch).

## Split watch-triage-waits and control-relaunch

The former `tests/fm-watch-triage-waits.test.sh` (67 case calls over the shared `tests/fm-watch-triage-helpers.sh`) and `tests/fm-control-relaunch.test.sh` (155 cases that also own their bodies) each held a serial shard alone.
They are now five and three files that are independently selectable by name.

`tests/fm-watch-triage-waits.test.sh` keeps the stale, wedge, busy-turn, and write-deferral cases (36); `tests/fm-watch-triage-waits-declared.test.sh` holds the declared-wait, restated-wait, and live paused-until cases (8); `tests/fm-watch-triage-waits-wedge.test.sh` holds the wedge-threshold and bounded paused-until recheck cases (9); `tests/fm-watch-triage-waits-pauses.test.sh` holds the captain-call churn and secondmate pause cases (8); `tests/fm-watch-triage-waits-away.test.sh` holds the away-record and quiet-record cases (6).
The cases keep living in `tests/fm-watch-triage-helpers.sh`, so the split is a partition of the call list and no body moves.

`tests/fm-control-relaunch-helpers.sh` owns the former suite's setup, fixtures, and helpers, a byte-for-byte move apart from its header comment, plus the one `control_relaunch_run` selector every group calls.
`tests/fm-control-relaunch.test.sh` keeps the same-harness contract, harness switches, profiles and model routing, the progress-note cases, and the pre-stop and post-stop failure cases (74); it also keeps the `--jev-guard` entry point.
`tests/fm-control-relaunch-recovery.test.sh` holds the gone-endpoint, relocation, Herdr reclaim, and held/dependency/continuation cases (45, including the 14 that require a compatible `tasks-axi`).
`tests/fm-control-relaunch-backends.test.sh` holds secondmate child-work, lifecycle-lock participation, TeamClaude, Herdr lifecycle admission, reboot recovery, and the quota routes (37, now 38 with the omp session-record `adopt` case); `fm-spawn --relaunch`'s own refusals stay in `tests/fm-control-relaunch.test.sh`.
Each group registers its cases in order and hands its arguments to `control_relaunch_run`, which accepts `[test_function_name ...]`, so a single case is selectable from the file that defines it; this positional selector replaced the former `FM_TEST_ONLY` hook.

The split preserves the combined suite's per-case shell state: control-relaunch never enabled `errexit` at file scope, and each group still sources the shared setup with `set -u` and its own temporary root, fixture-process registry, and `EXIT` cleanup.
Every helper and case body was compared definition by definition against the pre-split file and is byte-identical, except that three unregistered wrappers are gone: `test_pinned_personal_session_refuses_lifecycle_boundaries`, `test_proven_task_lifecycle_remains_available`, and `test_concrete_ask_lifecycle_boundaries` were reachable only through the removed `FM_TEST_ONLY` hook, and the positional selector runs only registered cases; the union of the registered lists is the same 155 cases with nothing duplicated or dropped.
The DeepSeek harness change then added `test_relaunch_refuses_contradictory_dsh_route_before_stopping` and `test_secondmate_config_dsh_relaunch_carries_own_session_model` to `tests/fm-control-relaunch.test.sh`, which makes that group 76 and the inventory 157.
The lease-only relocation change then added `test_relocation_refuses_a_non_lease_copy` to `tests/fm-control-relaunch-recovery.test.sh`, which, with the omp session-record `adopt` case and the unconfined omp retirement case `test_retiring_omp_for_an_unconfined_harness_removes_its_profile` in `tests/fm-control-relaunch-backends.test.sh`, makes the inventory 160.

`tests/fm-test-run-splits.test.sh` holds the partition: `test_control_relaunch_groups_partition_one_inventory` judges the three group files (in the array-nested mode, for the `test_omp_adoption` children) and `test_watch_triage_waits_groups_partition_one_inventory` judges the cases `tests/fm-watch-triage-helpers.sh` defines against the calls in `tests/fm-watch-triage.test.sh` and the five waits groups, both by the partition rules in the comment above `partition_problems` there, neither pins a case total, and `test_split_suites_stay_selectable_in_their_families` requires each group to stay independently selectable and to keep its family.

The `watcher-wake-lock` and `backend-dispatch` family memberships are otherwise unchanged; `backend-dispatch` is not an admitted `--jobs` family, so the control groups add no concurrency admission, and the waits groups join the already-admitted `watcher-wake-lock` family.
The first waits hints (351000, 712000, 148000, and 76000 ms) scaled the four local Ubuntu 26.04 container measurements (230 s, 465 s, 97 s, and 50 s) by about 1530 ms per measured second.
The first control hints (238000, 538000, and 447000 ms) were apportioned from the measured prefixes that did not hit a container-only node and harness gap.
All seven were then set so the unchanged twenty shards pass `--check-coverage` at `serial_max_ms` 1198995.
Each family's first hints summed to about 0.90 of the combined suite's last CI measurement (1287000 against 1433371 ms for waits, 1223000 against 1358153 ms for control); they sat deliberately below it to leave the twenty-shard cover inside the 1200000 ms target.
The first measured artifacts for the new files come from [run 40063531528](https://github.com/MrGTV-love/firstmate/actions/runs/40063531528): waits 364946, 655026, 136392, and 62759 ms; control 236454, 389108, and 481058 ms.
Those replace the apportioned estimates, and the unchanged twenty shards still pass `--check-coverage` at a modeled `serial_max_ms` of 1191981.
That run's observed worst serial shard was 1488349 ms (shard 13), above the target, because the shard held `tests/fm-slack-watch.test.sh` with no measured hint: the packer modeled it at the 45000 ms default while it took 462747 ms, and the shard also carried several other newly measured logs-only scripts that had no hint.
This refresh adds the measured hint for `fm-slack-watch` and for the other serial-lane scripts the run measured for the first time (`fm-spawn-model-pin` 33955, `fm-model-picker-shadow-spawn` 26389, `fm-slack-secret-scan` 17961, `fm-guard-audit-closure` 10258, `fm-model-picker-shadow` 8850, `fm-guard-lint` 4609, `fm-guard-telemetry` 3139, `fm-slack-intake-unchanged` 2972, `fm-guard-refcheck` 1329, and `tests/fm-retired-jev-posttool-advisory.test.sh` 1182 ms), and the twenty shards model at `serial_max_ms` 1198148.
The parallel lane needed a different correction, and the first attempt at it was wrong.
Dividing the concurrent samples by the 2026-10-22 inflation factor left the lanes balanced on paper but 1.85 times under-hinted at runtime on lane 1, and the two-bin model that pair fed under-predicted a real lane by 24 percent.
The refresh now stores each parallel script's measured three-abreast wall from [run 40121241146](https://github.com/MrGTV-love/firstmate/actions/runs/40121241146) and sets `PORTABLE_PARALLEL_EFFECTIVE_JOBS` to the job count, so the model packs the slots that actually run instead of applying a second contention factor.
That run also showed the lanes carried 3453612 ms and 2311994 ms of concurrent work - 33 percent apart on the larger lane despite a one percent hint balance - and the lane 1 membership modeled at 1209767 ms, just above the 1200000 ms budget, so `tests/fm-captain-hold-lifecycle.test.sh` and `tests/fm-arm-pretool-check.test.sh` moved from lane 1 to lane 2.
The measured lane sums were then 2871001 ms and 2894605 ms, a 0.8 percent imbalance, and `--check-coverage` reported `parallel_makespan_ms` 1117958 against the unchanged 1200000 ms parallel budget.
The backends group's main samples predate `test_omp_adoption`, so its hint is its slowest main sample (514105 ms, run 40121241146) scaled for that case: a local macOS run of the whole group took 639 s and 576 s without the case, and the case's 63 s there scales to 67.5 s for the later reused-PID test by a local macOS run of the case alone (54.4 s with it, 50.8 s without it), giving 514105 x 643.46 / 576 = 574316 ms.
That factor is a local estimate, not a CI measurement, and it predates the other-harness foreground shape of the non-omp process case; replace the hint from the group's own artifacts once main runs the adoption case.

## Split the fm-pr-merge suite

`tests/fm-pr-merge.test.sh` was the parallel lane's longest single script (1117958 ms in run 40121241146), so it set that lane's wall no matter how the rest packed.
It is now a shared helpers module plus three groups cut as contiguous slices of the former registration order, so the themes below are approximate at the slice edges.
The first group (50 at the split) is the review and captain-word authority with the GitHub outcome cases.
The second group (49) is the GitLab, Forgejo, reporting, and backlog cases, plus the argument/URL and multi-PR edge cases that fell in that slice.
The third group (50) is the check-run, rollup, waiver, and away-authority matrix.
Every helper and case body is a byte-for-byte move, each group registers its cases in order and hands its arguments to `pr_merge_run`, and `test_pr_merge_groups_partition_one_inventory` judges that cover by the partition rules above `partition_problems` in `tests/fm-test-run-splits.test.sh`, without pinning a case total.
Only `tests/fm-pr-merge.test.sh` stays in the proven-isolated parallel set, with its hint first apportioned from the former hint by case share (370000 ms) pending the first measured artifact for it; the [2026-10-26 refresh](#refresh-every-hint-from-three-green-main-runs) replaced that estimate with a measured 401410 ms.
`tests/fm-pr-merge-forges.test.sh` and `tests/fm-pr-merge-checks.test.sh` stay in the `pr-forge` family but out of the proven-isolated parallel set, because the 2026-10-24 portable-pool proof that would admit them did not pass cleanly ([isolation proof](fm-test-isolation-proof.md#fm-pr-merge-split-re-check)); they first ran in the portable serial remainder and now run with their family in the [portable family-parallel lane](#portable-family-parallel-lane); their serial hints were apportioned estimates pending measurement, so the packer did not model them at the 45000 ms default, and the [2026-10-26 refresh](#refresh-every-hint-from-three-green-main-runs) replaced them with measured 196785 ms and 282357 ms.
Both derive from 461903 ms, the former file's serial-era measurement in [run 39709903843](https://github.com/MrGTV-love/firstmate/actions/runs/39709903843), where the parallel jobs ran their scripts serially: `fm-pr-merge-forges` takes its 49-of-148 case share, from before the former file's 149th case landed (152927 ms, rounded to 153000), and `fm-pr-merge-checks` takes its share of the three groups' 2026-10-24 portable-proof time, 302702 of 730151 ms (191493 ms, rounded to 191000), because its cases run longer than the case count suggests.
With those hints the serial corpus had 318 members, 313 of them hinted with hints that summed to 23810727 ms, and the unchanged twenty-one serial shards passed `--check-coverage` at `serial_max_ms` 1144838 with `serial_unhinted=5`, the five result-delivery retirement tests then at the default weight.
With the two groups out of the parallel set, the lanes summed 2123043 ms and 2894605 ms, 26.7 percent apart, so `tests/fm-captain-hold-cleanup.test.sh` (366226 ms) moved from lane 2 to lane 1.
The lanes then summed 2489269 ms and 2528379 ms, a 1.5 percent imbalance, and `--check-coverage` reported `parallel_makespan_ms` 941010 at that change, set by `tests/fm-test-run.test.sh` alone in lane 1.
The four lint partition hints in `bin/fm-lint.sh` for the split files (1280, 1250, 240, and 1250 ms) are estimates sized from the former 3825 ms lint hint, not measurements, pending the first measured lint runs; they affect lint shard assignment only.

## Split the fm-lint suite

The 2026-10-25 main run measured `tests/fm-lint.test.sh` at 1241630 ms, the parallel lane's longest script and above the 1200000 ms budget on its own, so no packing could bring that lane under the target while it stayed whole.
It is now a shared helpers module plus four groups cut as contiguous slices of the former registration order, so the themes below are approximate at the slice edges.
The groups are changed-file and cache selection (21 cases), modes and installer and policy refusals (16), host slots and scheduling with memory-limit retry (19), and memory fallback and evidence, required bounds, the sidecar, seeded parity, and CI inputs (17).
Every helper and case body is a byte-for-byte move, each group registers its cases in order and hands its arguments to `fm_lint_run`, and `test_fm_lint_groups_partition_one_inventory` judges that cover by the partition rules above `partition_problems` in `tests/fm-test-run-splits.test.sh`, without pinning a case total; the split moved 73 cases.
The four parallel hints were apportioned from that measured 1241630 ms by case share (357000, 272000, 323000, and 289000 ms) as estimates pending the first artifacts for the groups; the [2026-10-26 refresh](#refresh-every-hint-from-three-green-main-runs) replaced all four with measured walls, and they were poor estimates: the groups measure 26825, 203319, 264177, and 673504 ms.
The same change rebalanced the two parallel lanes on their hint sums, 2772520 ms and 2772637 ms, after replacing only the former fm-lint hint, and re-sorts both lanes longest-hint-first; `--check-coverage` then reported `parallel_makespan_ms` 1004983 from lane 1's three-bin packing, a number the 2026-10-26 refresh supersedes.
Every other parallel hint still came from the previous refresh at that point, and the 2026-10-25 run measured the lanes 2.1 times apart, a larger runtime gap than those hints describe, so that hint balance did not claim a runtime balance.
The five lint partition hints in `bin/fm-lint.sh` for the split files (1083, 452, 1437, and 600 ms for the four groups and 552 ms for the helpers) are approximate sizing estimates from each file's line count at the split, with `tests/fm-lint-report.test.sh` rounded from 617 lines to 600, not measurements, and wait for the first measured lint runs; they affect lint shard assignment only.
The admission of the three new groups to the proven-isolated set rests on the evidence in the [fm-lint split re-check](fm-test-isolation-proof.md#fm-lint-split-re-check), and a full portable-pool proof remains outstanding.

## Refresh every hint from three green main runs

The 2026-10-26 refresh takes the slowest successful (`exit=0`, `gate_skip=false`) `duration_ms` per script across the `fm-test-timing-aggregate` artifacts of the three newest green main runs whose inventory carries the [fm-lint split](#split-the-fm-lint-suite): [40285405366](https://github.com/MrGTV-love/firstmate/actions/runs/40285405366), [40288417075](https://github.com/MrGTV-love/firstmate/actions/runs/40288417075), and [40308410676](https://github.com/MrGTV-love/firstmate/actions/runs/40308410676).
Those runs recorded 350, 350, and 355 portable lane records with every script exiting zero, and the slowest sample covers 300 of the 355 portable members: all 32 parallel and 268 serial.
The 55 members without a successful sample are the 51 `live-harness-optin` suites plus `tests/fm-backend-zellij-smoke.test.sh`, `tests/fm-backend-cmux-smoke.test.sh`, `tests/fm-omp-task-session-live-e2e.test.sh`, and `tests/fm-pi-windows-shell-invocation.test.sh`; their portable records are capability skips, so they keep the hints earlier refreshes measured for them.
Every parallel hint is now a measurement. The five apportioned values from the fm-lint split were the largest errors in either table: `tests/fm-lint.test.sh` carried 357000 ms against a measured 673504 ms and `tests/fm-lint-policy.test.sh` carried 272000 ms against 26825 ms, because case count does not predict the cost of the lint invocations behind each case.

The refresh also measured the model itself. Replaying each run's own per-script durations through the lane membership that ran and packing it into three bins reads 0.997 to 1.030 times that run's recorded lane wall: lane 1 read 1175963, 1166045, and 1175270 ms against 1141598, 1138429, and 1149828 ms, and lane 2 read 834790, 992226, and 784501 ms against 836218, 995436, and 786535 ms.
So the packing model is accurate to a few percent once its hints match the run, and now reads slightly high, and the 1004983 ms that the previous table modeled against a real 1141598 ms lane was stale hints, not a biased model.
Against the refreshed hints the membership that had been running modeled at 1176445 ms for lane 1 and 992226 ms for lane 2, which is the 19 minute critical path those runs actually took.
The rebalance moves `tests/fm-captain-hold-cleanup.test.sh`, `tests/fm-captain-hold-reconcile.test.sh`, and `tests/fm-crew-state.test.sh` to lane 2 and `tests/fm-captain-hold-lifecycle.test.sh`, `tests/fm-captain-hold-archive.test.sh`, `tests/fm-backend-herdr.test.sh`, `tests/fm-arm-pretool-check.test.sh`, `tests/fm-brief.test.sh`, `tests/fm-grok-harness.test.sh`, and `tests/fm-send-strict.test.sh` to lane 1, so the lanes sum 3088788 and 3089104 ms, 316 ms apart, and their three-bin packings model at 1030514 and 1030749 ms.
Replaying each run's durations through that membership puts a real lane at 991414, 1027567, and 958965 ms, so the reported 1030749 ms is about 0.4 to 7 percent high and a real lane drops from 19 to 16 or 17 minutes.

The refresh also removed the last default-weight members from the serial lane. Nine measured retiree suites (`tests/fm-retired-jev-channel-consistency.test.sh`, `-omp-result-screen`, `-producer-field-exclusion`, `-result-size-refusal`, `-trusted-read`, `-write-credential-noul`, `-write-judgment-unavailable`, `-write-remainder-shapes`, and `-write-secrets-kind`) had been packed at the 45000 ms default because an earlier note here said `bin/fm-guard-refcheck.sh` forbids retired ids in a hint table.
That is not what the guard does: its retirement check masks a file that names the retirement test's path before matching the retired guard id, so a test-runner table may name the test, and `bin/fm-guard-refcheck.sh` reports `resurrected=0` with all nine in the table.
At the default weight the nine added 405000 ms of phantom weight against 10340 ms of measured runtime, and `--check-coverage` refused twenty-one shards (`portable serial shard 1 of 21 packs 1201925ms above the 1200000ms target and beyond its own largest script (1036787ms), so the excess is packing`), which is correct: 25237258 ms over twenty-one shards cannot fit under the target.
Hinting them brings the serial sum to 24842598 ms and the same twenty-one shards pack at `serial_max_ms` 1183250 ms, so twenty-one stays the fewest shards that can pass: twenty would average 1242130 ms, already above the target, and no shard was added to hide an overweight hint.
`tests/fm-git-secrets.test.sh`, which also sat at the default weight, got its first measured hint (12328 ms) as the tenth such member.
A follow-up to that refresh drops the table's row for `tests/fm-jev-guard-producer.test.sh` (866 ms), which PR #242 deleted; the row was inert because the guard ignores a path that no longer exists, and the table now names no file that is gone.
`serial_unhinted` is now zero: every portable serial member has a measured hint.
Replaying the three runs' own per-script durations through the new assignment puts the slowest real shard at 1168860, 1170381, and 1179209 ms, so the model reads 0.4 to 1.2 percent high, and that slowest shard falls from the 1370959 ms the previous hints and assignment produced.
Per script the hints are conservative against every run separately: the ratio of hint to that run's sample is never below 1.000, with medians of 1.007, 1.022, and 1.030.

The first run to carry the refreshed table measured it out of sample: [run 40341624397](https://github.com/MrGTV-love/firstmate/actions/runs/40341624397) on [#267](https://github.com/MrGTV-love/firstmate/pull/267) took 682320 ms and 830886 ms in the two parallel lanes against the 1030514 ms and 1030749 ms models, and its twenty-one serial shards ran 954050 to 1278930 ms against a modeled 1183250 ms.
Each shard's recorded wall is 1.003 times the sum of that run's own script durations, so a shard wall tracks its contents exactly; what moves between runs of the same inventory is the per-script weight, which swung by up to 35 percent (`tests/fm-test-run.test.sh` 651089 ms in this run against 917462 to 925194 ms in the refresh runs, `tests/fm-public-followup.test.sh` 533790 ms against 443236 to 454243 ms).
So the refreshed table reads 7 percent high in aggregate on that run, 24842598 ms modeled against 23202718 ms recorded, and its heaviest shard still ran 8 percent over the modeled maximum, because one sample per script cannot absorb a swing of that size.
The 1200000 ms target therefore bounds the model, not the slowest real shard: it keeps the packing even and the workflow far inside the 60 minute job tier, and it does not claim that every shard finishes under 20 minutes.
Bounding real shard walls instead would take the mean of several runs plus a variance term rather than the slowest sample, which is a change to the weight basis and not to this table.
The seven-way concurrent evidence for the fm-lint groups in [fm-test-isolation-proof.md](fm-test-isolation-proof.md#fm-lint-split-re-check) still stands, and a full portable-pool isolation proof remains outstanding.

## Refresh the hints and shard count

On 2026-10-28 `bin/fm-test-run.sh --check-coverage` failed at main `8e1f3bf0e` (exit 1): `portable serial shard 1 of 21 packs 1205290ms above the 1200000ms target and beyond its own largest script (1036787ms), so the excess is packing`.
It had passed at `b34192a21` (`serial_max_ms=1193769`) and first failed at `a9838c1a3`, which joined `tests/fm-status-runaway-guard.test.sh` with a hint of 199417 ms from one local `bin/fm-test-run.sh` run.
The "Test coverage guard" and "Behavior portable parallel 1" checks fail on every pull request while main is in that state.
The cause is the hint basis, not a shard: three members entered the table without a CI sample (the local 199417 ms value, and two suites packed at the 45000 ms default), and the CI samples of the members measured in the newest runs had drifted from the 2026-10-26 table, 197 of 268 upward.
So this refresh repairs the table by the procedure in [Portable serial CI shards](#portable-serial-ci-shards), and no target is raised.

It takes the slowest successful (`exit=0`, `gate_skip=false`) `duration_ms` per script across the `fm-test-timing-aggregate` artifacts of the three newest green main runs: [40697506351](https://github.com/MrGTV-love/firstmate/actions/runs/40697506351), [40695923462](https://github.com/MrGTV-love/firstmate/actions/runs/40695923462), and [40690399356](https://github.com/MrGTV-love/firstmate/actions/runs/40690399356).
Those runs cover 270 of the 330 serial members: 197 hints rose, 71 fell, and `tests/fm-merge-prune.test.sh` and `tests/fm-pr-ready-reconcile.test.sh` gained their first measured hint.
No green main run yet carries the suites that landed after them, so five members take their sample from newer green pull-request runs, the way the 2026-10-21 refresh did: `tests/fm-status-runaway-guard.test.sh` 349169 ms (199417 ms before) from [40710096878](https://github.com/MrGTV-love/firstmate/actions/runs/40710096878) of PR #188, `tests/fm-home-writes.test.sh` 37642 ms and `tests/fm-retired-persistent-cd-guard.test.sh` 2647 ms from [40718399489](https://github.com/MrGTV-love/firstmate/actions/runs/40718399489) of PR #264, and the gate-skipped `tests/fm-write-confinement.test.sh` 889 ms (its slowest record across the six runs, also from 40718399489) and `tests/fm-remote-secondmate-stay-live-e2e.test.sh` 386 ms from [40691163806](https://github.com/MrGTV-love/firstmate/actions/runs/40691163806) of PR #212.
The other 55 members have no successful ungated sample in these runs and keep their hints.
The serial hints then sum to 27464684 ms, against 25312015 ms before (the 330 members with the 45000 ms default for the six that had no hint), and `serial_unhinted` is 0.

Against that table `--check-coverage` refuses twenty-one shards (`portable serial shard 1 of 21 packs 1307844ms`) and twenty-two (`portable serial shard 1 of 22 packs 1248539ms`).
It passes twenty-three (`serial_shards=23 serial_unhinted=0 serial_max_ms=1194350 serial_budget_ms=1200000`), but twenty-three leave 135316 ms of lane slack (23 x 1200000 - 27464684), less than one 1200000 ms target, so the [shard-count rule](#portable-serial-ci-shards) refuses them.
Twenty-four leave 1335316 ms and pass (`serial_shards=24 serial_unhinted=0 serial_max_ms=1144680 serial_budget_ms=1200000`), so twenty-four is the fewest serial shards that pass and keep one target of slack.
The packing target, the parallel budget, and the 60-minute job timeout are unchanged, and no test was skipped, removed, or loosened.
`PORTABLE_SERIAL_SHARDS` in `bin/fm-test-run.sh`, the `shard` matrix in `.github/workflows/ci.yml`, and the required-check list in `CONTRIBUTING.md` then all named twenty-four; the [2026-10-29 refresh](#portable-serial-ci-shards) moved them to twenty-five.
Replaying each of the three main runs' own per-script durations through the earlier twenty-three-shard assignment puts the slowest shard at 1188526, 1183517, and 1170514 ms, with 4 members filled from their hints; the model reads 7 to 9 percent high in aggregate (27464684 ms modeled against 25243431 to 25697152 ms replayed).
The same replay through the newer pull-request runs gives a slowest shard of 1209920, 1316807, and 1834041 ms, where run 40691163806 shows a shard far above the others whose cause this refresh did not investigate; the target bounds the model, not every real shard, as the 2026-10-26 note above already states.
The measurements are CI `duration_ms` records; the totals, replays, and the shard-count search are calculated from them with `bin/fm-test-run.sh --check-coverage` and `--list --lane portable-serial-<k>of23`; the twenty-four-shard assignment has not been replayed.

## Portable serial remainder

`portable-serial` includes every `tests/*.test.sh` that is not proven-isolated, not `real-herdr-gated`, and not in a family listed by `list_concurrent_safe_families`, plus `tests/fm-test-run.test.sh`, the runner contract group that [Parallel lanes](#parallel-lanes) describes.
It keeps lock, AFK, real tmux, daemon, the `live-harness-optin` family, GUI-backend, and other unproven work serial.
Membership is derived rather than enumerated, so a newly added test lands here by default.

## Portable family-parallel lane

`portable-family-parallel` holds the remaining scripts of the families in `list_concurrent_safe_families`, each admitted by a family proof in [fm-test-isolation-proof.md](fm-test-isolation-proof.md#family-concurrency-proofs).
The CI job `tests-portable-family-parallel` splits that lane into `portable-family-parallel-<k>of<n>` shards and runs each shard with `--jobs 3`.
The `portable-family-parallel` rows of `tests/manifests/weight-hints.tsv` store the measured three-abreast durations for those scripts (first populated on 2026-11-28 from green run [46192544400](https://github.com/MrGTV-love/firstmate/actions/runs/46192544400)).
Because `bin/fm-test-run.sh` executes distinct families in separate concurrent phases, `portable_family_parallel_assignments` uses family-pure slice allocation whenever the configured shard count is at least the number of non-empty concurrent-safe families: each family receives one or more dedicated shards proportional to its measured three-abreast weight, and its scripts are LPT-packed across only those shards so no runner pays cross-family serial barriers.
On the run 46192544400 measurements across eight shards (`pr-forge`: 2, `watcher-wake-lock`: 2, `standalone`: 1, `secondmate`: 1, `pure-contract-unit`: 1, `session-bootstrap`: 1), family-pure allocation drops the slowest shard's modeled three-abreast makespan from 40.7 minutes (mixed families) to 20.1 minutes with zero additional runners.
`bin/fm-refresh-test-hints.sh` refreshes those rows from `--jobs 3` samples only, by the procedure in [Portable serial CI shards](#portable-serial-ci-shards).
The `real-herdr` rows were refreshed from the same green run's `fm-test-timing-herdr-1` through `fm-test-timing-herdr-3` artifacts (19 scripts across 3 shards at 11.9 to 12.3 minutes).

## Portable serial CI shards

On green CI run [30725985757](https://github.com/kunchenguid/firstmate/actions/runs/30725985757), that remainder accumulated 19m04s of script time against a 20-minute job timeout.
On [PR 1495](https://github.com/kunchenguid/firstmate/pull/1495), its main step ran about 19m51s before the job was cancelled at that boundary.
`portable-serial-<k>of<n>` splits it across `n` separate CI runners.
Each shard is still strictly serial in itself, and separate runners mean no two of these stateful scripts ever share a machine, so the split needs no concurrency isolation proof.

`bin/fm-test-run.sh` owns `n` and refuses any lane whose `of<n>` disagrees with it.
`.github/workflows/ci.yml` writes no shard count: its `pr-plan` job reads every lane name from `bin/fm-test-run.sh --list-lanes`, and each matrix entry carries the lane it runs, so the workflow cannot disagree with the runner about `n`.

Assignment is longest-processing-time bin packing over the per-script `portable-serial` duration hints in `tests/manifests/weight-hints.tsv`.
[Verification inputs](#verification-inputs) owns the measurement provenance and exceptions.
Thirteen supplemental hints come from the complete green [run 37404365422](https://github.com/MrGTV-love/firstmate/actions/runs/37404365422), whose nine serial shard summaries all report `failed=0`: every then-unhinted serial script measured with `exit=0` and `gate_skip=false`.
Fork-main supplemental maxima are retained where they exceed the shared baseline, including the former combined host's 877426 ms in [run 37774962436](https://github.com/MrGTV-love/firstmate/actions/runs/37774962436) (historical calibration only after the split) and skill-pick's 120549 ms in [run 37778222434](https://github.com/MrGTV-love/firstmate/actions/runs/37778222434).
`tests/fm-spawn-retained-copy.test.sh` carried a supplemental local, non-CI hint of 59225 ms from a successful runner invocation on macOS arm64 on 2026-10-10 UTC (`exit=0`, `gate_skip=false`) until the 2026-10-24 refresh replaced it with its CI measurement.
An unfinished or failed invocation is not a healthy duration sample.
On 2026-10-07, 32 previously missing hints were added from successful completed per-script records in the portable-serial timing artifacts of [run 37619080376](https://github.com/MrGTV-love/firstmate/actions/runs/37619080376).
That run was not green: its successful records supplement the retained baseline, while failed and unfinished invocations supply no hints.
Capability skips measure only the portable gate path, not the opt-in live scenario.
A script with no hint gets the conservative `PORTABLE_SERIAL_DEFAULT_WEIGHT_MS` default.
Hints only affect balance: the coverage guard keeps the partition complete and disjoint whatever they say, so a stale hint costs a slower shard rather than lost coverage.
Shard selection checks the complete assignment generator before consuming its output; a generation failure refuses the lane instead of returning a successful partial list.
Runner regressions check standalone shard unions with five, six, and twenty added scripts, and require a failed producer to refuse without publishing a partial list.
Balance is still worth keeping current, because enough unmeasured scripts let one shard carry more than twice another shard's real work and reach the job cap while another runner sits idle.
`bin/fm-test-run.sh --check-coverage` reports the unmeasured share as `serial_unhinted=` and refuses past `PORTABLE_SERIAL_MAX_UNHINTED_PERCENT`.
That catches missing hints, not stale existing hints: the host suite still had a 41512 ms hint after growing to over 1000 seconds in CI, so the old split placed it beside another 12 minutes of work while passing the guard.
Refresh the hints whenever a serial member grows materially or the lane gains scripts, rather than waiting for missing-hint coverage to trip.
Choose the fewest shard count that passes and leaves lane slack of at least one shard target (`PORTABLE_SERIAL_MAX_WEIGHT_MS`): the shard count times the target, minus the serial hint sum, is at least the target.
A count that passes with less slack is refused, because the next unhinted member or upward refresh pushes every packing of it over the target.

`bin/fm-test-run.sh` owns the per-shard packing, so its `--check-coverage` output is the current account of lane size and coverage rather than a copied inventory.
Its header and `--help` own the modeled-budget check and output fields; read the current estimates from `--check-coverage` instead of retaining copied lane sums here.
[`tests/fm-test-run-serial-shards.test.sh`](../tests/fm-test-run-serial-shards.test.sh), in `test_portable_serial_packing_budget_boundary`, verifies through the executable runner that a lone script above the budget is accepted, that a multi-script shard summing to exactly the budget is accepted, and that the same shard one millisecond above it is refused as exceeding its own largest script.
The boundary, inventory-growth, generation-failure, and duplicate-refusal fixtures share tiny serial timing inputs independent of production hint growth; the boundary cases raise the seeded script, plus three more scripts to 700000 ms in the packed-shard refusal fixture, and every other member stays at its tiny fixture hint. The boundary cases also pin `PORTABLE_SERIAL_DEFAULT_WEIGHT_MS` to their filler weight, so a new unhinted suite cannot outweigh their seeded scripts. The separate real-repository coverage check continues to validate the actual timing table and packing budget.
The family-admission regression executes fixture members through the real runner and checks execution, the proven worker cap and external-path refusal, rather than nesting watcher lifecycle suites and their independent startup deadlines. Those real suites retain their own complete lane membership.
The former combined `tests/fm-watch-triage.test.sh` measured 1355995-1429810 ms in the latest three main runs, so no shard count could fit it within the unchanged 1200000 ms packing target.
Its 159 existing cases now run exactly once across `tests/fm-watch-triage.test.sh` (93 classifier, signal, delivery, and heartbeat cases) and `tests/fm-watch-triage-waits.test.sh` (66 stale, wait, escalation, and away-mode cases); that waits half is now four groups, as [Split watch-triage-waits and control-relaunch](#split-watch-triage-waits-and-control-relaunch) describes.
Both source the unchanged definitions and fixture setup in `tests/fm-watch-triage-helpers.sh`; each invocation has its own temporary root and registered watcher cleanup.
The stock macOS `FM_TEST_ONLY` regression remains selectable through the original script.
No sleeps, production deadlines, test assertions, or case bodies were shortened or removed.
Initial group hints are 415321 ms for signal/delivery and 1026519 ms for stale/wait, derived from the timestamped case completions in the same three successful CI invocations.
Each log contains the identical ordered sequence of 159 `ok -` reports; successive timestamp differences assign every elapsed interval to its case, including suite startup in the first interval.
Sum the slowest observed interval per retained case and charge the maximum final cleanup interval (1613 ms) to each new group.
This conservatively replays observed CI work, but is not a measurement of independently launched groups; refresh both hints from their own successful runner artifacts after CI exercises the split.
The upstream-sync merge added `tests/fm-project-mode.test.sh` and `tests/fm-self-repo-role.test.sh` to the serial lane; their default weights packed the largest shard at 1210091 ms.
Their hints (496 ms and 7316 ms) and the `tests/fm-secondmate-busy-contract-live-e2e.test.sh` hint (5810 ms, replacing an unmeasured 90000 ms estimate) are the successful `exit=0`, `gate_skip=false` records from the serial shards of [run 38679906333](https://github.com/MrGTV-love/firstmate/actions/runs/38679906333) on 2026-10-15; the live suite's record measures the ordinary portable gate path, not its opt-in live scenario.
On 2026-10-15, `bin/fm-test-run.sh --check-coverage` reported `serial_shards=14 serial_unhinted=0 serial_max_ms=1198243 serial_budget_ms=1200000`; this is a dated packing check, not a measured new-head CI duration.
Before integration, the guard repair's native hints produced `serial_shards=14 serial_unhinted=0 serial_max_ms=1197356 serial_budget_ms=1200000`; that historical packing check does not describe the rebased head.
Rebasing the repair onto `8221de43a082aef5d0368cfdfb9512810b0d71e5` preserves both sets of measured hints but invalidates prior reviewed-head continuity and downstream head evidence.
The existing pipeline must restart validation from Review and refresh downstream checks and PR evidence for the integrated head; neither historical estimate is a new-head CI pass.
The Jev shell-gate retirement added `tests/fm-retired-jev-shell-model-gate.test.sh`, `tests/fm-retired-jev-shell-outage-admissions.test.sh`, and `tests/fm-retired-jev-shell-outage-deny.test.sh` to the serial lane; their default weights packed serial shard 1 at 1204794 ms.
Their hints (1853, 2347, and 2712 ms) are the successful `exit=0`, `gate_skip=false` records from the serial shards of [run 40122298914](https://github.com/MrGTV-love/firstmate/actions/runs/40122298914) on 2026-10-24.
On 2026-10-29 seven hints were refreshed to the slowest successful sample across the serial timing artifacts of seven green runs (main runs 40759914461 and 40832695566; pull-request runs 40827497484, 40838643674, 40839568269, 40839791616, and 40845126476).
`tests/fm-remote-secondmate-trace-context.test.sh` moved from 288623 to 969822 ms (observed 602140-969822 ms), and it had left serial shard 17 at 23.2-29.8 minutes against a 20-minute target.
`tests/fm-status-runaway-guard.test.sh`, `tests/fm-control.test.sh`, `tests/fm-wake-drain-open-decisions-cursor.test.sh`, `tests/fm-guard-audit-closure.test.sh`, `tests/fm-guard-lint.test.sh`, and `tests/fm-test-reap-orphans.test.sh` were the other six hints more than fifteen percent below their observed maximum.
Replaying each run's recorded script durations through the twenty-four-shard membership of these hints puts the longest serial shard at 20.1-20.9 minutes in all seven runs, against 20.9-29.8 minutes observed, with an unchanged total of 432-451 serial-script minutes.
This is a replay of recorded durations, not a measured CI run.
The refreshed serial hints sum to 28352649 ms, so twenty-four shards still pass `--check-coverage` (`serial_shards=24 serial_unhinted=0 serial_max_ms=1181663 serial_budget_ms=1200000`) but leave only 447351 ms of lane slack (24 x 1200000 - 28352649), less than one 1200000 ms target, and the [shard-count rule](#portable-serial-ci-shards) refuses them.
Twenty-five leave 1647351 ms and pass (`serial_shards=25 serial_unhinted=0 serial_max_ms=1134269 serial_budget_ms=1200000`), so twenty-five is the fewest serial shards that pass and keep one target of slack.
`PORTABLE_SERIAL_SHARDS` in `bin/fm-test-run.sh`, the `shard` matrix in `.github/workflows/ci.yml`, and the required-check list in `CONTRIBUTING.md` then all named twenty-five (briefly twenty-seven in `#480`).
The six concurrent-safe families then moved into the [portable family-parallel lane](#portable-family-parallel-lane), which holds 154 scripts, and those three places moved to twelve serial shards before the 2026-11-28 refresh from green run [46192544400](https://github.com/MrGTV-love/firstmate/actions/runs/46192544400) added the 21 previously unhinted serial scripts (`serial_unhinted=0`) and refreshed 143 measured serial entries (sum 14746312 ms), moving `PORTABLE_SERIAL_SHARDS` to fourteen (`serial_max_ms=1060488`, slack 2053688 ms = 1.71 targets); read the current packing from `--check-coverage`.
The same scripts run, so serial-script minutes do not change, but the twenty-fifth shard adds one job's setup; the twenty-five-shard assignment has not been replayed.
The estimates use per-file maxima from different runs, not measured rebalanced jobs or an end-to-end latency guarantee.
Even so, maxima from five runs do not establish a P95 or guarantee future headroom.
Job timeouts remain hang tripwires under the policy in [Timeouts](#timeouts) below; they are not the desired healthy duration.
`tests/fm-ci-workflow.test.sh` compares the parsed CI matrix to the executable runner lanes, and the runner rejects parallel `--jobs` on a serial lane even when that shard has only one member.

Refresh the CI-derived hints with `bin/fm-refresh-test-hints.sh`; its header owns the sample rules and options.
It merges the slowest successful `duration_ms` per lane and script into `tests/manifests/weight-hints.tsv` and then runs `bin/fm-test-run.sh --check-coverage`:

```sh
bin/fm-refresh-test-hints.sh --from-github --repo <owner/repo> --runs 3
bin/fm-refresh-test-hints.sh --input-dir <downloaded-timing-artifacts>
```

The refresher writes the candidate hints file before it runs the guard, so a guard refusal exits non-zero and leaves the candidate in place for inspection.
The nightly workflow makes no commit and uploads its run provenance as an artifact even when the refresh fails.
It adds the candidate hints file and its patch only when the refresher wrote a candidate, and a guard refusal still turns the run red.

A timed-out shard may upload no artifact, so include a complete green run or the slowest scripts go unmeasured in exactly the shard that needs them most.
Completed shards from a partial run can supplement that complete baseline, but never treat missing tail scripts or the timeout duration as successful samples.
Measure native-Windows-only scripts through the focused Git Bash runner and retain that `duration_ms` separately, because the portable CI shards skip them.

## Coverage guard

`bin/fm-test-run.sh --check-coverage` first validates `tests/manifests/` in `validate_test_manifests` and fails closed on a missing, malformed, duplicate, or unknown-family manifest entry; [`tests/fm-test-manifests.test.sh`](../tests/fm-test-manifests.test.sh) owns those refusal cases and also runs the guard on the checked-out manifests, so a manifest-only PR on the fast gate runs the guard on the real checkout.
It then verifies that the parallel lanes partition the proven-isolated set, less `tests/fm-test-run.test.sh`, which runs [serially](#parallel-lanes).
It also verifies that the parallel lanes, portable family-parallel lane, portable serial lane, and real-Herdr family are disjoint and cover every `tests/*.test.sh` script.
It separately verifies that the portable family-parallel, portable serial, and real-Herdr CI shards are non-empty, disjoint, and together equal their lanes.
Its hint-coverage and modeled-budget checks are described in [Parallel lanes](#parallel-lanes) and [Portable serial CI shards](#portable-serial-ci-shards); neither replaces inspection of actual CI timing artifacts.

Merge-integration fixtures preserve teardown's completion and custody prerequisites: capacity releases an unfinished worker only through retained captain-authorized discard words, and a missing-copy spend case records its merged PR before ordinary completion. Neither fixture bypasses process auditing or local-slot ownership.
Captain-hold cleanup fixtures initialize the synthetic project registry in their shared home builder, including for missing-copy scouts. Interrupted-return cases require teardown's actual worktree-return failure before checking the retained record and answer/replay behavior.
The Herdr recovery lab loads its run, backlog, and wake dependencies once in the parent shell, shared by the offline process smoke and later live cases. The smoke loads the production local-state collector and executes inventory and reaping in a subshell; it verifies owned-process removal and unrelated-process survival.
The retained open-work scan fixture observes the complete ledger's actual overdue obligation before beginning its unchanged watcher-delivery wait, matching the synchronous collector fixtures' publication-before-delivery ordering. Its shared launcher sets unrelated cadence intervals above the missing-file age sentinel, so empty fixture homes do not start real summary refreshes or checks. Collector and delivery timeout values are unchanged; collector survival, no overlapping scans, and durable wake checks remain required.
The runner and CPU-pass fixtures resolve their generated Python wrappers' shebangs through `sys.executable`, not `command -v`: a PATH entry can be a shell-based version-manager shim, which macOS cannot use to interpret another script's Python body.
[`tests/fm-open-loops.test.sh`](../tests/fm-open-loops.test.sh) owns collector no-progress cancellation coverage: a stalled source command's TERM-resistant descendants are cleaned up, and its expiry reports the configured no-progress interval with the captured output.
[`tests/fm-open-loops-silence.test.sh`](../tests/fm-open-loops-silence.test.sh) owns the case where a hung nested crew-state read is cut by its own bound while the snapshot source still answers.
Herdr lifecycle fixtures model both registration and foreground processes: an unregistered live harness is not a shell-only husk, and live-owner attribution may refuse before checkout inspection. Refusal coverage checks unchanged metadata and endpoint state with no lifecycle input. Fake omp executables answer the supported-version probe separately from catalog or environment output, and generated-extension fixtures include their runtime imports and host registry API.
Changed-only selection classifies retained-spawn coverage in `backend-dispatch`; a task-copy production change selects it alongside `secondmate` safety coverage.
The Jev guard suite reads ledger permission bits through Node's filesystem API on both Linux and macOS; a BSD/GNU `stat` fallback can mix filesystem diagnostics into the mode and falsely reject a private ledger.
The bearings Perl-timeout fixture includes `uname` for the PR library's cached platform lookup during contribution coverage, while still excluding `timeout` and `gtimeout`. A stalled GitHub read must therefore reach the Perl bound and return the ordinary snapshot with PR availability disclosed, rather than exit during dependency initialization.

## Timing artifacts

Portable shards, each portable family-parallel and portable serial shard, and each Herdr shard upload runner-generated timing JSON.
`bin/fm-test-run.sh --aggregate-json` creates the combined summary artifact.
`.github/workflows/ci.yml` owns the exact artifact names and aggregation wiring.
Each script record carries `duration_ms` and, when the host-wide slot gate wrapped the script, `cpu_ms`.
`cpu_ms` is one process-tree CPU sample taken by `bin/fm-duration.py gate` when the command exits, using the same accounting its progress runner uses for stall detection: `/proc` `utime+stime+cutime+cstime` on Linux, native libproc usage on Darwin, so a descendant reaped during the run is counted through its parent's waited-child time.
A killed or orphaned subtree is not counted, because nothing waits for it back up to the wrapper, and work a suite leaves running past the sample is not counted either.
It is evidence, not a classifier: a low ratio of CPU to wall time says the suite was not computing, which is equally consistent with waiting on I/O, on a lock, on a fixed `sleep`, or competing for a loaded runner, and the sample is taken once at the end rather than continuously.
The runner records no value when that wrapper did not run or when the per-script bound killed the suite, since that CPU never reaches the sample, or when the sample itself is unavailable, as when the native Darwin read of the wrapper fails, and the aggregate carries the field through unchanged.

## Lint partitions and end-to-end latency

`bin/fm-lint.sh` owns three canonical CI partitions, each attempting source-following ShellCheck analysis with dataflow local to each root and running workflow validation and backend-purity checks.
Its `fm_lint_partition_weight_hints` table contains the slowest successful per-root duration from the two partitions' `partition-N.roots.tsv` sidecars in the three main runs of the 2026-10-13 serial refresh in [Verification inputs](#verification-inputs); the 2026-10-24 serial refresh did not remeasure it.
The seven captain-hold roots have no lint measurement of their own yet: their rows divide the former combined file's 12745 ms in proportion to each file's bytes, so refresh them from the next three main runs' sidecars.
The four teardown rows (`tests/fm-teardown-cleanup.test.sh` 4219, `tests/fm-teardown-helpers.sh` 2194, `tests/fm-teardown-pool.test.sh` 2043, and `tests/fm-teardown.test.sh` 1830) divide the former combined file's measured 10286 ms by each file's line share; they are not measurements, so replace them from the lint sidecars of the next three Ubuntu main runs.
The four control-relaunch rows (`tests/fm-control-relaunch.test.sh` 2922, `tests/fm-control-relaunch-recovery.test.sh` 2724, `tests/fm-control-relaunch-backends.test.sh` 2997, and `tests/fm-control-relaunch-helpers.sh` 1839) divide the former combined file's measured 9888 ms roughly by each file's line share, with the backends and helpers rows scaled by their growth to 2123 and 1325 lines for the omp `adopt` cases; they are not measurements, so replace them from the lint sidecars of the next three Ubuntu main runs.
The telemetry records ShellCheck 0.11.0 on Linux x86_64, Ubuntu 24, image `20261004.327.1`.
Longest-processing-time packing uses those durations, not direct file bytes: equal byte totals previously carried 1240 and 1781 seconds of measured lint work in run 38312847224.
The script header owns missing-root fallback and partition syntax; local worker balancing and its telemetry weight fields still use direct bytes.
Refresh the duration table from successful `end` records' `duration_ms`, retaining complete canonical root coverage independently of hints.
`tests/fm-lint.test.sh` proves the measured-cost selection with equal-byte roots whose independently seeded durations require a different split.
CI requires its per-root bounds, so an unenforceable deadline or address-space limit refuses lint rather than running uncapped; the script header owns the envelope, per-root execution contract, and memory fallback.
Its `--list-files` interface exposes partition membership; `tests/fm-lint.test.sh` verifies complete/disjoint executed roots, changed-source selection, and shared-cache invalidation.
`tests/fm-lint-report.test.sh` verifies initial analysis flags, fallback reporting, and seeded finding parity.
The workflow uploads each partition's quiet telemetry plus its per-root lifecycle sidecar to distinguish analysis cost, memory use, and host contention.
No fast mode, path skips, or paid runner provisioning is part of the partition layout; ordinary PRs replace the partitions with the changed-file lint described below.
The [lint script header](../bin/fm-lint.sh) owns host-wide slot controls and queue-time accounting; `tests/fm-lint-slots.test.sh` covers the CPU-derived cap, concurrent admission, per-run fair share between unequal runs, FIFO progress without barging past older or stopped waiters, cache-hit slot bypass, ungated fallback, inherited-slot lifetime, queued-root timing, and the macOS resident-memory watch's bound, footprint bound, narrower retry, owner-loss cleanup, own-tree sampling, reader reply deadlines, stalled-reader replacement, and restart limit, plus refusal of a test shim that resolves to itself.

The [lint script header](../bin/fm-lint.sh) owns local dependency discovery, conservative unresolved-import selection, and successful-result cache controls; these do not replace joint source analysis.
Regression fixtures exercise cross-file missing-argument findings through direct and private source routines, deleted sources, concurrent reuse, changed binaries, and the separation between fast and full analysis.
Spawn, control, and remote secondmate relaunch obtain configuration inheritance through their shared launch-policy import rather than importing it again.
The shared Claude-launcher library uses that caller-provided configuration dependency rather than importing it a second time.
Spawn also obtains classification and PR helpers through its definition-of-done import, and timeout helpers through its backlog-transition import, instead of duplicating those source graphs with direct imports.
The policy library's lazy wake import uses the existing canonical-owner analysis boundary, while the wake owner remains in the complete lint inventory.
`tests/fm-test-run-changed.test.sh` verifies changed status and UTC owners through the runner's authoritative consuming-family map.
ShellCheck 0.11.0 can treat a dynamically named `printf -v` in a subshell-sourced library as a write to `$!`. The timeout TERM-forwarding and Herdr recovery fixtures annotate only the resulting SC2031 false positives at immediate background-PID captures; launches, waits, and cleanup assertions remain unchanged.

A same-host Darwin cold comparison on 2026-10-04 (UTC), using ShellCheck 0.11.0 with `/usr/bin/time -l "$SHELLCHECK" --norc --external-sources -- <root>`, recorded the following direct analyzer high-water RSS in bytes, wall seconds, and starting 1-minute load.
The before source was the pre-partition implementation; the after source was the ownership-corrected working copy, not a committed-head or CI validation.
Both roots exited 0 before and after, without success-cache reuse.

| Root | Before RSS bytes | After RSS bytes | Before wall seconds | After wall seconds | Before load | After load |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `tests/fm-pending-reply.test.sh` | 1,555,906,560 | 923,418,624 | 63.47 | 127.55 | 26.43 | 57.77 |
| `bin/fm-watch.sh` | 1,342,930,944 | 1,507,655,680 | 138.85 | 215.09 | 30.96 | 47.61 |

Pending-reply's observed peak was lower, but watcher's was higher and both wall times increased under higher host load; these measurements do not establish a general cold-memory or latency improvement.
Seeded joint checks retained SC2119 across the pending import seams, watcher UTC import, and resolve caller; owner-only and hidden-source counterfactuals did not retain that call-dependent finding.
Cache reuse remains a local optimization, not a Linux CI duration, aggregate RSS, or P95 claim.
macOS cannot exercise the CI address-space limit; required-bounds coverage must still run on a host that can enforce it.

The longer-term performance objective remains a complete green run under fifteen minutes including start delay; a passing packing model does not establish that latency.
The immediate packing target is the runner's modeled script budget, not a claim that more shards alone can make an indivisible script faster.
The runner's `--list-lanes` and the jobs and matrices in [`.github/workflows/ci.yml`](../.github/workflows/ci.yml) enumerate the full-suite shards on `main` and full-CI PRs.
Ordinary PRs run only the shards that hold one of their selected tests: `pr-plan` uploads the `--changed` selection, lists the lanes holding it with `bin/fm-test-run.sh --list-lanes --only-file`, and each planned lane runs `--lane <lane> --only-file` on that list, plus the macOS job when shell files change.
A filtered shard runs a subset of its scripts, so it never needs more time than the full-suite run of that shard.
`pr-plan` escalates a PR to the full matrix (`full-matrix`, capped at `max-parallel: 24`) only on the `full-ci` label, while `core-infra` edits run their changed-test selection plus the `portable-parallel-1` canary shard and unmapped or full-suite base-library expansions run `portable-parallel-1`, leaving complete 37-job coverage to rolling `main`.
On every run, `ci-gate` reads the results of all other jobs, the PR cancel job included, and is the single required CI context.
On a same-repository pull request, the `cancel-on-failure` job starts once the planner, lint, coverage, and invariant jobs have reported, then cancels the rest of the run at the first failed, cancelled or timed-out job.
It reads the run's job list once a minute, so about 16 concurrent watchers fit inside the per-repository 1,000-requests-an-hour `GITHUB_TOKEN` budget, and a replay of 205 PR runs measured a peak of 6 concurrent watchers.
A rate-limited watcher fails open: after 5 consecutive failed job-list reads it exits green, CI gate is unaffected, and only that run's runner savings are lost.
GitHub cancels only whole runs, so waiting for those cheap checks is what keeps a behavior failure from cutting them short.
The serial, family-parallel, and Herdr matrices also fail fast on pull requests, which stops a failed shard's siblings without a token.
Main pushes keep every result, so a broken trunk shows every failure at once.
Fork pull requests keep every result except that in-matrix fail-fast, because their read-only token cannot cancel a run.
A pull request with two independent behavior failures therefore shows only the first per run.
Because the gate needs the cancel job, a green pull request run waits for its last poll, and a run cancelled from outside while it polls ends red.
Compare complete before/after runs, preserve cancelled and partial-run evidence, and measure a representative normal-run sample before claiming a P95 improvement.
The workflow retains per-PR supersession and coalesces `main` pushes into `ci-main-full` with `cancel-in-progress: true` over the 24-slot-capped `full-matrix`, so at most one live `main` run uses at most 24 Linux slots and reserves at least 16 slots for PR checks.
The compliance workflow keeps its own event semantics.

## Local entry points

[CONTRIBUTING.md](../CONTRIBUTING.md) owns the local test policy and common entry points.
`bin/fm-test-run.sh --help` owns exact lane names, changed-file selection (including retired assets), and bounded `--jobs` mechanics.
Changed-file selection maps the flat omp bordered captures to `fm-composer-lib.test.sh` and the native-band captures, including both 18.8.1 directory and linked-worktree layouts, to `fm-composer-native-band.test.sh`; unrelated flat captures still require a consumer mapping.

## Timeouts

CI job timeouts follow one four-tier policy, so the workflow reads as a policy rather than as a collection of per-job numbers.
Every tier is a hang tripwire with headroom above the healthy duration, never a packing estimate or a runtime target.
A lane that reaches its tier bound needs investigation and a distribution or runtime fix.
Inside every lane, `bin/fm-test-run.sh` runs each script under its no-progress guard (its `--help` owns the rule), so one wedged script fails by name with its last output line instead of holding the job to its tier bound.
The bounds sit at true extremes, far above healthy duration, so a loaded runner slowing a healthy lane does not reach them, and they are never a target for new work to grow into.

| Tier | Jobs | Bound | Rationale |
|---|---|---|---|
| Fast | PR gate planner, CI gate, coverage guard, repo invariants, timing aggregate, pinned tool release assets | 5 minutes | Seconds-long local work, so the tripwire only catches a hung runner. |
| Normal | lint partitions, PR changed lint, portable parallel shards, portable family-parallel shards, portable serial shards, CPU pass concurrency proofs, macOS stock Bash | 60 minutes, one value shared by every job in the tier | One shared hang tripwire keeps every ordinary test and lint lane on the same policy instead of allowing per-lane packing estimates or one-off caps to set the bound. |
| Heavy | Herdr, full-matrix | family-run step 60 minutes under a 120-minute job-level last-resort backstop | Across the last 30 completed `ci.yml` runs (run numbers 425 to 454), the 29 successful family-run steps took 13m51s to 17m12s. Three times the longest is 51m36s, so the step is capped at 60 minutes, an extreme hang tripwire a loaded runner does not reach. It fails a wedged suite while the `always()` cleanup and timing upload still run, and the job cap only catches a hang outside that step. |
| Watcher | PR cancel job | 360 minutes, GitHub's hosted maximum, as an outer cap only | The job watches until every other job has ended, so their own timeouts end it first, and a Herdr job that starts late and fails near its own limit still triggers the cancel. Reaching the cap means a job was still unfinished after six hours, and CI gate waits on that job anyway. |

[`.github/workflows/ci.yml`](../.github/workflows/ci.yml) holds the executable values and names each job's tier beside its `timeout-minutes`.

Inside `tests/fm-remote-secondmate-lifecycle-e2e.test.sh`, the remote recovery watcher wait allows 150 seconds of polling: the watcher's 120-second relaunch bound plus startup and wake overhead.
It still requires a successful relaunch, exactly one captain-facing wake, the durable wake and relaunch records, a fresh live remote endpoint, and the preserved host route.
This fixes the former 30-second observation window, which could stop a healthy relaunch before its own deadline; it does not change production relaunch bounds or CI job timeouts.
The same test declares its inherited config inputs in `remote_env`, so adding unrelated production defaults cannot lengthen its bounded inheritance and launch-barrier setup.

[`tests/fm-ci-workflow.test.sh`](../tests/fm-ci-workflow.test.sh) holds the policy against the parsed workflow: every job belongs to exactly one tier, the workflow carries exactly four distinct job-level values, the fast tier stays within 5-10 minutes, the normal jobs share one 60-minute budget, the Herdr family-run step is the 60-minute tripwire below its 120-minute job backstop with an `always()` teardown after it, and [`tests/fm-ci-cancel-on-failure.test.sh`](../tests/fm-ci-cancel-on-failure.test.sh) holds the PR cancel job's outer cap at the 360-minute hosted maximum, above every other job's timeout.
A passing coverage guard does not establish a healthy job duration; refresh the healthy figures above from the lanes' uploaded timing artifacts.

## Merge-group cumulative sharding

[`.github/workflows/pr-gate.yml`](../.github/workflows/pr-gate.yml) triggers on `merge_group: types: [checks_requested]` alongside `pull_request` (`branches: [main]`) and `workflow_dispatch`.
Every `merge_group` queue entry isolates concurrency by `merge_group.head_sha` with `github.run_id` fallback, evaluates `FM_CI_EXPECTED_HEAD` cleanly to empty string when `merge_group.head_sha` is absent, binds aggregate `EXPECTED_BASE` directly from `merge_group.base_sha`, and fails closed across separate `mg_head_*` and `mg_base_*` guards before falling back to `HEAD^1` or `github.sha` while fetching reachable `B_k` bases.
[`ci/pr-gate.py`](../ci/pr-gate.py) raises `MAX_MACOS_SHARDS` to `8` alongside `MAX_LINUX_SHARDS=8` (running up to 3 parallel workers per macOS shard and 4 per Linux shard), enforces exact ancestry and exact `FM_CI_EXPECTED_HEAD` / `plan.git` / lane `verdict-*.json` identities across `plan`, `run`, and `aggregate`, and fails closed via `check_merge_group_budget` on `merge_group` when packed critical-path turnaround exceeds `1320s`.
[`tests/fm-slack-watch-edge.test.sh`](../tests/fm-slack-watch-edge.test.sh) exports all 49 `X1..X49` edge cases across balanced `test_*` functions registered in `fm_slack_edge_cases` before `-- "$@"` for `fm_test_run_cases`, allowing [`ci/pr-gate.py`](../ci/pr-gate.py) to split and pack the suite across shards by calibrated case durations without skipping assertions.
