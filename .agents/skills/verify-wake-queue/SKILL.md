---
name: verify-wake-queue
description: Model-check the durable wake queue with TLA+. Load before changing how bin/fm-wake-lib.sh fm_wake_append numbers or writes wake rows, or how bin/fm-wake-drain.sh claims, presents, cuts off, or consumes them, and when a wake seems to have vanished without being shown.
user-invocable: false
disable-model-invocation: false
metadata:
  internal: true
---

# Verify the wake queue

The wake queue is how a stuck worker reaches firstmate: the watcher appends a `stale:` or `signal:` row, main drains it, handles it, and acknowledges it.
This skill checks one promise about that path with the TLC model checker, over every interleaving of appends, drains, acknowledgements, receipts, producer crashes, and power losses within the bounds below.

- **Property (safety, `NoUnseenConsumption`):** a row leaves `state/.wake-queue` only after main was shown it.
- **Property (safety, `NoReceiptRowRetiredUnread`):** an on-receipt row, such as `check: captain inbox note <id>`, leaves the queue only after its owner's receipt exists (`bin/fm-inbox.sh drain --ack <id>` for a note).
- **Property (liveness, `EveryWakeConsumed`):** every on-present row that reaches the queue, and every on-receipt row once its receipt exists, is eventually consumed.
- **Harm when broken:** a wake about a stuck task disappears unseen, or a note's only reminder is retired while the note is unread, and firstmate never reaches out about it.

Rows have one of two kinds.
On-present rows (signal, stale, check, deadline) may retire once main was shown them, because the clock raises a lost one again.
On-receipt rows (inbox note, Slack request, procevent, inactive outcome) retire only when their receipt exists; an inactive outcome's receipt is written by the acknowledgement itself, before it consumes the row, and the other kinds' owners write theirs independently.

## Why the counter is replaced by rename

This model first found a real defect, now fixed: `fm_wake_append` rewrote the counter with `printf '%s\n' "$seq" > "$seq_file"`, and the redirection empties the file before printf writes.

1. The watcher appends a wake; it gets seq 1.
2. A second append empties `.wake-queue.seq` and dies before printf writes.
3. Main drains: it is shown row 1 and its acknowledgement cutoff is 1.
4. The next append reads the empty counter as 0 and appends a new wake as seq 1 again.
5. Main runs the printed `--ack-through 1`; the acknowledgement removes every row at or below the cutoff, so both rows go.
6. The second wake was never shown to main.

The code now writes the counter to a temp file and `mv`s it over `.wake-queue.seq`, and an existing counter that is unreadable or not a number fails the append instead of restarting at 0.
Nothing is synced to disk, so after a power loss a queued row can outlive its counter update; the append therefore numbers above both the counter and every queued row.
Never reintroduce a write or read path that can make the counter go backwards.

## What the model covers

| Model action | Code | Commit last confirmed |
| --- | --- | --- |
| `AppendBegin`, `AppendFinish`, `AppendCrash` | `bin/fm-wake-lib.sh` `_fm_wake_append_row_locked`, the counter read, queued-seq floor, temp-file write and `mv`, and row append (`:2923-2953`) | `e0a5924ee` plus the later queued-seq floor change |
| `PowerLoss` | no code: the counter and queue writes are unsynced | `e0a5924ee` plus the later queued-seq floor change |
| `Drain` | `bin/fm-wake-drain.sh` `main_claim_candidate_locked` (`:217`) with no cutoff, the actor view and print (`:1300-1333`), `ACK_THROUGH` (`:1326`) | `e0a5924ee` |
| `AckFix` | `bin/fm-wake-drain.sh` first ack lock hold: `PRESENTED_MAX`, claim candidate with cutoff, `ACK_ROWS_TMP`, claim commit (`:1058-1092`) | `e0a5924ee` |
| `AckFix`'s `Retirable` | per-row-kind retirement: main keeps an on-receipt row with no receipt queued and retires every other row it fixed; today main's acknowledgement refuses the whole range instead (`gate_unacked_inbox_notes_locked`), and only the away daemon's `--keep-unacked-notes` keeps the row | target, not yet in code |
| `AckConsume` | `bin/fm-wake-drain.sh` second ack lock hold: queue rewrite keeping rows not in `ACK_ROWS_TMP`, claim release (`:1140-1187`) | `e0a5924ee` |
| `Receipt` | the owner's receipt for an on-receipt row: `bin/fm-inbox.sh drain --ack <id>` for a note; the other on-receipt kinds' owners | target, not yet in code |

Sync commit: `e0a5924ee`, for every row not marked target.
Move it forward only after you confirm, at the new commit, that each action above still matches its code line for line.
`git diff e0a5924ee -- bin/fm-wake-lib.sh bin/fm-wake-drain.sh` shows what changed since; line numbers drift, so find each step by the function and variable names above.

Each model action is one hold of `.wake-queue.lock` or one unlocked step, as in the code.
`LockFree` stands for that lock: main acts only when the producer is not mid-append, and a producer that dies mid-append loses the lock as a dead owner (`fm_lock_try_acquire`).

## Scope and bounds

- Bounds: 3 appends and 1 producer crash or power loss; the same result holds at 5 appends with 3.
- Actor: main only.
  Branch grants (`.branch-eligible-rows`) are left out; main consuming a row a stale grant reserved is documented design (`docs/watcher-continuity.md`), not modelled here.
- Fairness: main's drain and acknowledgement are weakly fair, so `EveryWakeConsumed` holds only while main runs; `verify-task-lifecycle` checks what reaches the captain when main never does.
  Receipt owners have no fairness.
- Left out: the recovery marker and its generation, spills, check-event dedupe, status presentation, teardown pruning, torn `>>` lines, queue rows lost to a power loss, an acknowledgement cutoff reused after a power loss, and a main session dying between drain and ack.
- Rows that `fm_wake_print_deduped` folds into a later row of the same kind and key count as shown.
- A pass covers this model at these bounds, not the shell scripts themselves.

## Run it

```sh
.agents/skills/verify-wake-queue/check.sh                                   # WakeQueue.cfg
.agents/skills/verify-wake-queue/check.sh variants/ack-before-receipt.cfg   # one past mistake
```

Exit 0 means every property holds; TLC exits nonzero on a violation (12 for an invariant, 13 for a temporal property) and prints a path to it.
A run takes a few seconds.
It needs a Java runtime (`brew install openjdk`) and TLC 2.19 from the TLA+ Toolbox (`brew install --cask tla+-toolbox`); `FM_TLA_JAVA` and `FM_TLA2TOOLS_JAR` override the paths.
Read every result with the pstack `/statechart` skill: it tells a violation as its shortest path in plain words, and on a pass it draws how the queue moves between states.

## Using it on a change

1. If your diff touches a line in the coverage table, or anything that decides a row's seq, which rows main claims, the cutoff, or which rows the acknowledgement removes, this skill applies.
2. Mirror the change in the matching action of `WakeQueue.tla`, keeping one action per lock hold.
3. Run the check and each variant; `WakeQueue.cfg` passes and each variant fails as its `Violates:` line says, so any difference is new.
4. Tell a real bug from a modelling error: replay the counterexample against the code, step by step.
   If every step is something the code can do, it is a bug; report it with the path in the code's words and do not weaken the property.
   If a step is something the code cannot do, the model is wrong; fix the action and name the code that rules the step out.
5. When the model again matches the code, update the table's lines and move the sync commit.

`variants/ack-before-receipt.cfg` retires every row at or below the cutoff whatever its kind, as the acknowledgement did before `875d3e9ee`; TLC reports `NoReceiptRowRetiredUnread` violated, with a note row drained and acknowledged before its receipt.
This check has also been seen to fail on two broken variants that are not kept as configs.
Modelling the old truncating counter write in `AppendCrash` and also removing the queued-seq floor from `AppendBegin` makes TLC report `NoUnseenConsumption` violated; with the floor kept, the check passes.
Changing `ACK_THROUGH`'s `print max + 0` to `print max - 1` and mirroring it in `Drain` makes TLC report `EveryWakeConsumed` violated, with the newest wake shown and acknowledged forever but never consumed.
