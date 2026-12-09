# Formal model of the WAL change feed

## Purpose

`wal_feed.qnt` is a [Quint](https://quint.sh) model of bier's WAL change
feed: PostgreSQL, `Bier.Wal.Consumer`, `Bier.Wal.Buffer`, the SSE subscribers
of `Bier.Events`, `Bier.Wal.Watcher`, and clients that follow the documented
reset contract. The model checker explores every interleaving of those
processes within small bounds and checks the feed's promises (never a silent
gap, only an announced reset), both to show that the design keeps them and to
find the interleavings where it does not. A passing check says nothing about
whether the Elixir matches the model: the mapping below is maintained by
hand, and replaying model traces against the code is a later round.

"The design" and "the plan" below are the working documents this round was
built from. Like the project's other specs and plans they are kept out of the
published tree (`.claude/specs/`, `.claude/plans/`, git-ignored); everything
needed to run and read the model is in this file.

## Install and run

Everything here is a development tool; nothing is a Mix dependency.

```sh
mise install                # node 26 and Temurin 21, pinned in mise.toml
cd formal && npm ci         # Quint, pinned exactly in package.json
```

The first `quint verify --backend=tlc` downloads the TLC jar into
`~/.quint`; the first `quint test` downloads Quint's Rust evaluator there too.

| npm script | What it runs |
|---|---|
| `npm run typecheck` | `quint typecheck` on the model and the scenario tests |
| `npm test` | the scenario tests (`wal_feed_test.qnt`) |
| `npm run smoke` | the tooling smoke test: TLC checks a liveness property under weak fairness |
| `npm run simulate` | the random simulator on `safety` (cheap, shallow: see "Bounds checked") |
| `npm run verify` | every exhaustive safety run behind the Results table (`scripts/verify-all.sh`) |
| `npm run verify:liveness` | the exhaustive liveness runs (`scripts/verify-liveness.sh`) |

One exhaustive run by hand:

```sh
npx quint verify configs/wf_core.qnt --main=wf_core --invariant=s1_noSilentGap \
  --backend=tlc --tlc-config=tlc.json
```

`tlc.json` gives TLC 12 GB of heap and one worker per core. Three helper
scripts, all plain Python 3:

- `scripts/check.py MAIN:PROPERTY ...` finds the file that defines `MAIN`,
  runs that command, keeps TLC's log in `states/`, and prints one summary
  line per run (result, distinct states, depth, wall time, trace length). It
  stops a run after 30 minutes (`--minutes N`) or when less than 10 GB of
  disk is left, since TLC spills its queue to disk (the plan's
  `wal_feed_tiny` took 49 GB before it was stopped). `--temporal` checks a
  temporal property instead.
- `python3 -I scripts/tlc_trace.py states/MAIN.PROPERTY.log` prints a
  counterexample one state per step, with the action that led to it: the
  first thing to read when a check fails. (`--out-itf` does not work with
  the TLC backend.)
- `scripts/export_tla.py MAIN` captures the TLA+ that Quint hands to TLC
  (`quint compile --target=tlaplus` fails on this model), for the deadlock
  check.

### Liveness route

Liveness route: `tlc-backend`. `npx quint verify toy_liveness.qnt
--temporal=reachesThree --backend=tlc` fails with a stuttering
counterexample, and `--temporal=fairReachesThree` (the same property under
`weakFair`) passes, so Quint's TLC backend really checks temporal properties
under weak fairness (Quint 0.35.0, Temurin 21.0.13.1, TLC as fetched by Quint).

Quint's TLC backend runs TLC with `-deadlock` (deadlock checking off), and
`quint verify --invariant` cannot ask whether an action is enabled. The
deadlock check (`noDeadlockBeforeQuiescence`) therefore runs TLC on the
exported TLA+ with deadlock checking on; see "Liveness".

## Action-to-code map

| Model action | File | Function (what it stands for) |
|---|---|---|
| `dbCommit` / `dbCommitOf` | PostgreSQL | a committed transaction, decoded by pgoutput |
| `dbFailover` / `dbFailoverOf` | PostgreSQL | a promoted standby or a cutover: a new epoch, LSNs may go back |
| `bufInsertNext` | `lib/bier/wal/buffer.ex` | one `:ets.insert` of `handle_call({:append, entries}, ...)`, with `anchor/2`, `restore_oldest/3`, `evict/2` |
| `bufRelationChange` | `lib/bier/wal/buffer.ex` | the same insert after `intern_relation/3` found a changed relation (`forget_table/2`) |
| `bufCrash` | `lib/bier/wal/buffer.ex` | the Buffer process dies (its ETS tables go with it) |
| `bufRestart` | `lib/bier/wal/supervisor.ex` | `:rest_for_one`: Consumer terminated, `Buffer.init/1` (generation 0, epoch nil), fresh Consumer |
| `bufNewGeneration`, `bufAppendStart`, `bufDrop` | `lib/bier/wal/buffer.ex` | `new_generation/2`, `append/2`, `drop/2`; standalone only for scenario tests (the Consumer calls them) |
| `replayPlan` (pure) | `lib/bier/wal/buffer.ex` | `handle_call({:replay_plan, ...})`, `other_epoch?/2`, `before_floor?/2`, `stale?/3` |
| `entriesAfter` (pure) | `lib/bier/wal/buffer.ex` | `collect_after/4` |
| `conConnect` | `lib/bier/wal/consumer.ex` | reconnect, `handle_connect/1` (IDENTIFY_SYSTEM), `handle_result/2` for it, `identified/1`, `create_slot/1` |
| `conSlotFail` | `lib/bier/wal/consumer.ex` | `handle_result(%Postgrex.Error{}, ...)`: retry on a backoff |
| `conSlotOk` | `lib/bier/wal/consumer.ex` | `handle_result(results, ...)`: the slot exists (stream starts at the current LSN), `Buffer.new_generation/2` |
| `conAnnounceRestart` | `lib/bier/wal/consumer.ex` | the rest of that `handle_result/2`: `Events.table_subscribers/1` and the `stream_restarted` sends |
| `conTakeTx` | `lib/bier/wal/consumer.ex` | `handle_event(%{kind: :commit})` -> `deliver/4`: `retain/2` (`Buffer.append/2`), or for an oversized one `forget/2` (`Buffer.drop/2`) |
| `conAppendFailed` | `lib/bier/wal/consumer.ex` | `retain/2`'s `catch :exit`: `history_evicted` to the transaction's tables |
| `conBroadcastNext` | `lib/bier/wal/consumer.ex`, `lib/bier/events/registry.ex` | one `Events.broadcast_table/3` of `deliver/4` (lookup and sends) |
| `conAppendLate` | `lib/bier/wal/consumer.ex` | MUTATION `broadcast_before_append` only |
| `conDisconnect` | `lib/bier/wal/consumer.ex` | `handle_disconnect/1` (between callbacks only) |
| `conCrash` | `lib/bier/wal/consumer.ex` | the consumer process dies at any point; restarted alone |
| `subConnect` / `subConnectOf` | `lib/bier/events.ex` | `handle/2` up to `feed_available/2`, then `stream/6`'s `send_chunked(200)` and `chunk(conn, SSE.preamble())` |
| `subRegister` | `lib/bier/events.ex`, `lib/bier/events/registry.ex` | `stream/6`: `Registry.register_table/3` per table |
| `subReadEpoch` | `lib/bier/events.ex` | `stream/6`: `wal_epoch/2` (`Buffer.epoch/1`, nil on exit) |
| `subCheckFlag` | `lib/bier/events.ex` | `stream/6`: `Bier.Wal.feed_stopped?/1` then `close_with(:feed_stopped)`, or `resume/3` with no `Last-Event-ID` |
| `subReadGeneration` | `lib/bier/events.ex` | `replay_from_buffer/4`: `Buffer.generation/1` (exit is a reset) |
| `subPlan` | `lib/bier/wal/buffer.ex` | `replay_after/5`: first `GenServer.call(server, plan)` |
| `subTraverseNext` | `lib/bier/wal/buffer.ex` | `traverse/4`: `collect_after/4` for one table, from ETS in the caller (`ArgumentError` is a reset) |
| `subReplan` | `lib/bier/wal/buffer.ex` | `replay_after/5`: the second plan call, then the sorted entries |
| `subWriteReplayNext` | `lib/bier/events.ex` | `replay/4`'s `Enum.reduce_while`: one frame, id stamped with `sub.epoch` |
| `subReceive` | `lib/bier/events.ex` | `loop/6`: `deliver_wal_event/7`, `deliver_reset/7` (re-reads the epoch on `stream_restarted`), `close_with(:feed_stopped)` |
| `subServerClose` | `lib/bier/events.ex` | `close_with(:token_expired | :revoked)` or `:overloaded` -> `finish/4` -> `release/1` |
| (every ending) `releaseP` | `lib/bier/events.ex` | `finish/4` -> `release/1`: unregister, drain |
| `cliBootstrap` | client | the bootstrapping `GET` (first stream, and after every `bier:reset`) |
| `cliDisconnect` | client | the client or the network goes away; the stream notices on its next write and releases |
| `supGiveUp` | `lib/bier/wal/supervisor.ex` | the restart budget is exhausted; `restart: :temporary`, Buffer and Consumer gone |
| `watSetFlag` | `lib/bier/wal/watcher.ex`, `lib/bier/wal.ex` | `feed_stopped/2`: `Bier.Wal.mark_feed_stopped/1` |
| `watSnapshotSubscribers` | `lib/bier/wal/watcher.ex` | `feed_stopped/2`: `Events.Registry.table_subscribers/1` |
| `watTellNext` | `lib/bier/wal/watcher.ex` | `send(pid, :bier_wal_feed_stopped)` to one of them |
| `idleAtQuiescence` | (none) | a stutter allowed only at rest, for the deadlock check |

## What the model leaves out

From the design's non-goals:

- Auth, the privilege recheck, column filtering, rendering, pgoutput
  decoding, and NOTIFY `channel=` delivery. A subscription here is a set of
  tables and nothing else.
- Real time. Backoffs, heartbeats, token expiry and the restart budget's time
  window are "may happen at any point" (`conDisconnect`, `subServerClose`,
  `supGiveUp`), not durations.
- CI. Nothing here runs in `mix precommit` or the workflow.
- The schema-cache and supervision models, and replaying model traces
  against the Elixir.

Simplifications made while building it, each chosen so that it removes
states without removing an interleaving the properties care about:

- **Merged steps.** IDENTIFY_SYSTEM and CREATE_REPLICATION_SLOT's request are
  one step (`conConnect`): nothing else observes the state between them. The
  Buffer's reply to `append/2` is merged into its last insert, and a stream's
  `release/1` into whichever step ends it. A registry lookup and the sends
  that follow it are one step (`sendToTable`): a recipient cannot tell them
  apart, because a registration that lands in between is a registration that
  missed the lookup either way.
- **Where a disconnect can land.** `conDisconnect` happens only while the
  Consumer waits for the server (creating the slot, or streaming), because
  Postgrex.ReplicationConnection runs `handle_disconnect/1` between
  callbacks, never inside `handle_result/2` or `handle_data/2`. `conCrash`
  can land anywhere.
- **The client's record.** A client keeps only the set of events it received,
  its last frame, its `Last-Event-ID` and a few flags; the frame-by-frame
  history the plan described (`frames`) is replaced by ghost flags that the
  delivering step sets when a frame breaks S3 or S6. `replayed` is built from
  a set and sorted, as `replay_after/5` sorts.
- **Environment features behind a switch.** The constant `ENV` turns on
  oversized transactions, transactions that put two events on one table
  (`dup_tables`), a DDL that drops a table's history (`ddl`, at most once,
  modelled inside an insert), slot-creation failures, server-side closes, and
  the give-up. The focused configurations enable only what they exercise;
  `wf_env` and the plan's instances enable all of it.
- **Table order.** `traverse/4` visits the tables in the order the
  subscription lists them. The model fixes one order (`TABLE_ORDER`, a fold
  over the set of tables) and relies on the transaction shapes being
  symmetric in the tables. The order is the backend's: the Rust evaluator
  gives `B` before `A`, TLC gives `A` before `B`. The scenario tests are
  written against `TABLE_ORDER`, so they hold under either.
- **Cursors.** A cursor is `(lsn, seq)` with an epoch beside it. A failover
  (`dbFailoverOf`) may move the LSN back by one, which is enough to reuse an
  LSN across epochs. S1 and S6 therefore compare events by commit order
  (their transaction's index in the log), not by LSN.
- **What a failover is.** `dbFailoverOf` happens only while the Consumer is
  disconnected: a promotion or a cutover drops the replication connection.

## Bounds checked

The plan's own instances, `wal_feed_tiny` and `wal_feed_small`, are kept in
`wal_feed.qnt` as written, but neither can be explored exhaustively in 30
minutes (see "The plan's instances" below). The exhaustive results come from
seven focused configurations instead (`configs/*.qnt`), each switching on
one group of behaviours on top of a common core, so that every interleaving
of that group with the core is covered and every run finishes. Every one has
`TABLES = {A, B}` and `MAX_TX_EVENTS = 2`.

| Configuration | Subscribers | Transactions | Ring limit | Consumer restarts | Buffer crashes | Reconnects | Epochs | `ENV` |
|---|---|---|---|---|---|---|---|---|
| `wf_core` | 1 | 2 | 1 | 0 | 0 | 1 | {1} | none |
| `wf_restarts` | 1 | 2 | 1 | 1 | 0 | 1 | {1, 2} | `slot_failure` |
| `wf_crash` | 1 | 2 | 1 | 0 | 1 | 1 | {1} | none |
| `wf_env` | 1 | 2 | 1 | 0 | 0 | 1 | {1} | all six |
| `wf_txs` | 1 | 3 | 2 | 0 | 0 | 1 | {1} | none |
| `wf_subs` | 2 | 2 | 1 | 0 | 0 | 0 | {1} | `give_up` |
| `wf_faults` | 1 | 2 | 1 | 1 | 1 | 1 | {1, 2} | `slot_failure` |
| `wf_giveup` (liveness only) | 1 | 2 | 1 | 0 | 0 | 1 | {1} | `give_up` |
| `wal_feed_tiny` (plan) | 1 | 2 | 1 | 1 | 1 | 1 | {1} | all six |
| `wal_feed_small` (plan) | 2 | 3 | 2 | 2 | 1 | 2 | {1, 2} | all six |

"Consumer restarts" bounds `conCrash`/`conDisconnect` and, separately, slot
failures; "Reconnects" is per client, after its first connect. The design's
suggested bounds (2 subscribers, 3–4 transactions, 2 restarts, 2 reconnects)
are covered piecewise, not all at once: what no configuration has is two
subscribers together with restarts, crashes or a third transaction.

## Results

Every run is `quint verify --backend=tlc` (TLC, breadth-first, 12 workers,
12 GB heap) on an arm64 Mac with 12 cores and 32 GB of memory;
`scripts/check.py` prints each line. "States" is distinct states, "depth"
the length of the longest shortest path TLC explored. FAIL cells name the
finding the counterexample was triaged to, with the trace length.

### The design as it stands

| Property | `wf_core` | `wf_restarts` | `wf_crash` | `wf_env` | `wf_txs` | `wf_faults` | `wf_subs` |
|---|---|---|---|---|---|---|---|
| S1 no silent gap | FAIL F1, 15 states (91 K, 17 s) | FAIL F1, 15 (2.6 M, 33 s) | FAIL F1, 15 (393 K, 19 s) | FAIL F1, 15 (2.4 M, 20 s) | FAIL F1, 15 (568 K, 21 s) | FAIL F1, 15 (7.8 M, 35 s) | FAIL F1, 17 (7.9 M, 43 s) |
| S2a replay has planned entries | PASS | PASS | PASS | PASS | PASS | PASS | PASS |
| S2b replay prefix-closed | PASS | PASS | PASS | PASS | FAIL F2, 28 (1.8 M, 33 s) | PASS | PASS |
| S3 epochs match | PASS | FAIL F3, 17 (3.7 M, 45 s) | FAIL F3, 14 (248 K, 11 s) | FAIL F3, 15 (1.5 M, 15 s) | PASS | FAIL F3, 14 (4.6 M, 24 s) | FAIL F3, 14 (4.4 M, 26 s) |
| S4 nobody left on a stopped feed | PASS | PASS | PASS | PASS | PASS | PASS | PASS |
| S5 resets follow restarts | PASS | PASS | PASS | PASS | PASS | PASS | PASS |
| S6 live frames in order | PASS | PASS | PASS | PASS | PASS | PASS | PASS |
| Full space (each PASS above) | 205 K states, depth 37, 16–17 s | 11.3 M, depth 44, 133–142 s | 2.9 M, depth 42, 22–45 s | 13.0 M, depth 43, 65–68 s | 3.2 M, depth 47, 44–50 s | 201.9 M, depth 49, 925–942 s | 182.5 M, depth 44, 1,108–1,131 s |

S1's first counterexample is F1 everywhere, so a configuration's S1 result
says nothing about whatever else could break S1 there: that is what the
repaired runs below are for.

### With the assumed repairs

`REPAIRS = Set("snapshot_replay", "register_before_preamble",
"event_epoch")`, checked as `safety` (the conjunction of all seven):

| Configuration | Result | States | Depth | Wall |
|---|---|---|---|---|
| `wf_core_repaired` | PASS | 181,941 | 35 | 11 s |
| `wf_restarts_repaired` | PASS | 9,915,642 | 41 | 53 s |
| `wf_crash_repaired` | PASS | 2,412,742 | 40 | 20 s |
| `wf_env_repaired` | PASS | 10,627,026 | 41 | 60 s |
| `wf_txs_repaired` | PASS | 2,796,249 | 45 | 23 s |
| `wf_faults_repaired` | PASS | 162,424,640 | 47 | 782 s |
| `wf_subs_repaired` | PASS | 120,924,527 | 42 | 844 s |

So, apart from F1, F2 and F3, the design keeps all seven safety properties
at these bounds.

One repair at a time, to tell which finding blocks what:

| Configuration | Repairs | S1 |
|---|---|---|
| `wf_core_register` | `register_before_preamble` | PASS (181,091 states, depth 35, 17 s): F1 is the only thing breaking S1 in the core |
| `wf_txs_snapshot` | `snapshot_replay` | FAIL, 15 states (554 K, 19 s): F1 |
| `wf_txs_atomic` | `atomic_append`, `register_before_preamble` | FAIL, 24 states (1.35 M, 30 s): F2 survives the design's own proposed repair |

### Witnesses

Each witness was checked as `not(w)`; a counterexample means the situation
is reachable.

| Witness | Configuration | Reached in |
|---|---|---|
| `w_replayReturnedEntries` | `wf_core` | 24 states |
| `w_evictionDuringReplay` | `wf_txs` | 29 states |
| `w_restartDuringResume` | `wf_restarts` | 20 states |
| `w_giveUpDuringRegistration` | `wf_env` | 7 states |
| `w_clientReconnected` | `wf_core` | 6 states |
| `w_duplicateDelivered` | `wf_core` | 27 states |

### The plan's instances

| Run | Result | States explored | Depth reached | Wall |
|---|---|---|---|---|
| `wal_feed_tiny`, S1 | FAIL: F1, 15 states | 24,607,006 | 18 | 97 s |
| `wal_feed_tiny_repaired`, `safety` | not finished: stopped at 30 min, no violation so far | 364.6 M+ | 26+ | 30 min |
| `wal_feed_small_repaired`, `safety` | not finished: stopped by the disk guard after 17 min (TLC's queue had filled the disk to 10 GB free), no violation so far | 224.7 M+ | 13+ | 1,000 s |

Neither repaired instance finished, so they are not results: they only say
that nothing went wrong in the part of the space TLC reached. The plan's
fallback (lower `MAX_RECONNECTS`, then `MAX_TXS`, then `SUBS`, never below
`wal_feed_tiny`) ends at `wal_feed_tiny`, which itself does not finish, so
the focused configurations above stand in for it: each covers a slice of
`wal_feed_small`'s behaviours exhaustively, at the cost of the combinations
listed under "Bounds checked".

### Liveness

Route: `tlc-backend` (see "Liveness route" above). `fairness` is weak
fairness of every Consumer, Buffer and Watcher action and of each
subscriber's own steps; the environment (commits, failovers, disconnects,
crashes, give-ups, server closes, the client's bootstrap and disconnect)
gets none, so it may always decline to act. `l1_unfair` and `l2_unfair` are
the same properties without `fairness`.

`noDeadlockBeforeQuiescence` is checked by TLC's own deadlock detection on
the TLA+ Quint generates (`scripts/export_tla.py`, then `java … tlc2.TLC`
without `-deadlock`). The only step enabled at rest is `idleAtQuiescence`,
so any state with no enabled step is a state where the feed got stuck short
of rest. As a check that the detection is live, deleting
`idleAtQuiescence` from the generated `step` makes TLC report "Deadlock
reached" after 11,245 states.

| Property | Configuration | Result | States | Depth | Wall |
|---|---|---|---|---|---|
| `noDeadlockBeforeQuiescence` | `wf_core` | PASS | 204,727 | 37 | 1 s (TLC alone) |
| `noDeadlockBeforeQuiescence` | `wf_core_repaired` | PASS | 181,941 | 35 | 1 s |
| `noDeadlockBeforeQuiescence` | `wf_subs_repaired` | PASS | 120,924,527 | 42 | 11 min 41 s |
| `l1_unfair` (no fairness) | `wf_giveup` | FAIL, as it must: a stutter after the give-up, 12 states | 131,291 | 14 | 12 s |
| `l2_unfair` (no fairness) | `wf_core` | FAIL, as it must: a stutter in the middle of an append, 17 states | 119,138 | 19 | 12 s |
| `l1_stoppedFeedEndsStreams` | `wf_giveup` | PASS | 1,389,365 | 42 | 110 s |
| `l1_stoppedFeedEndsStreams` | `wf_giveup_repaired` | PASS | 1,136,653 | 40 | 81 s |
| `l2_eventsDeliveredOrReset` | `wf_core` | FAIL: F1, 15 states (below) | 103,324 | 17 | 12 s |
| `l2_eventsDeliveredOrReset` | `wf_core_repaired` | PASS | 181,941 | 35 | 16 s |
| `l2_eventsDeliveredOrReset` | `wf_giveup_repaired` | PASS | 1,136,653 | 40 | 45 s |
| `l1_stoppedFeedEndsStreams` | `wf_subs_repaired` | not finished: stopped at 30 min | 20.9 M+ | 19+ | 30 min |
| `l2_eventsDeliveredOrReset` | `wf_subs_repaired` | not finished: stopped at 30 min | 35.7 M+ | 21+ | 30 min |

With two subscribers TLC's liveness checking (which keeps the behaviour
graph, not just the states) explores about 1 M distinct states a minute
against the 121 M the safety run found, so neither run could finish in the
plan's 30 minutes; following the plan, liveness is reported for the
one-subscriber configurations only. Nothing was found in what was explored,
which is not a result.

L1 runs on `wf_giveup` (the core plus the give-up) because in `wf_core` the
feed is never stopped and L1 holds vacuously; it did, `l1_unfair` included,
which is how that was noticed.

`l2_eventsDeliveredOrReset` on the design as it stands fails on F1 in its
liveness form: the client bootstraps, a transaction commits before the slot
exists, the `stream_restarted` announcement goes out before the stream
registers, and from then on the client is owed that transaction's event for
ever, with every process at rest and nothing left to send it a reset. With
the repairs it holds.

### What was not checked

- Two subscribers together with consumer restarts, Buffer crashes, failovers
  or three transactions, in one run: the plan's `wal_feed_small` does not
  finish, and no focused configuration combines them.
- Liveness with two subscribers (both runs stopped at 30 minutes).
- `npm run simulate` is the random simulator: cheap, but it does not
  backtrack and rarely reaches the deep states, so a clean run of it means
  little. Every result above is from TLC.
- Whether the Elixir matches the model. The action-to-code map is kept by
  hand; nothing replays model traces against the code yet.

## Mutation checks

Each `MUTATION` breaks one design step in the model; the property that step
protects must then fail. Every mutation runs on the repaired design (so that
the findings cannot be what fails) minus `event_epoch`, which would make S3
hold by construction, with only the behaviours it needs
switched on (`configs/mutations.qnt`), and every counterexample was read to
confirm it shows the mutation and not F1–F3.

| `MUTATION` | Design step removed | Must violate | Violated | Trace | Run |
|---|---|---|---|---|---|
| `no_second_plan` | `replay_after/5`'s second plan call | S2a | yes | 26 states | 8.9 M states, 50 s |
| `announce_before_flag` | the Watcher sets the flag before it snapshots the subscribers | S4 | yes | 10 states | 23 K, 12 s |
| `skip_post_register_check` | `stream/6`'s flag check after registering | S4 | yes | 11 states | 32 K, 12 s |
| `replay_before_register` | registering before replaying | S1 | yes | 31 states | 179 K, 13 s |
| `reset_per_attempt` | bump and announce only once a slot exists | S5 | yes | 5 states | 193, 12 s |
| `reset_before_bump` | `new_generation/2` before the `stream_restarted` sends | S3 | yes | 13 states | 591 K, 14 s |
| `broadcast_before_append` | `retain/2` before the broadcast | S6 | **no** (PASS, 286 K states, depth 37, 14 s) | — | — |
| `broadcast_before_append` | (same) | S1 | yes | 29 states | 262 K, 14 s |

Three of the rows needed the model or the configuration changed before they
measured what they claim; each change was made after reading the passing or
misleading run, and none touches what the as-is or repaired runs check:

- `reset_per_attempt` first passed because its configuration allowed no slot
  failure at all (`MAX_RESTARTS = 0` also bounds slot failures). With one
  allowed it fails in 5 states.
- `skip_post_register_check` first passed on the repaired design. The model
  merges `feed_available/2` (in `handle/2`) into the stream's first step, so
  with `register_before_preamble` the registration lands in the same step as
  the first flag check and a second check can never matter. In the code,
  authorization runs between the two, so the second check is still needed.
  The mutation now runs without that repair (`snapshot_replay` only) and
  fails S4.
- `replay_before_register` first failed S1 with F1's own trace: deferring
  registration for every stream reopens the bootstrap window that
  `register_before_preamble` closes. The mutation now defers registration
  only for a stream that has a replay to do (a `Last-Event-ID`), and its
  31-state trace is the step's own failure: an event appended after the
  traversal and broadcast before the late registration is never delivered.

`broadcast_before_append` does not break S6 and cannot: live frames come out
of a FIFO mailbox in the order the one Consumer broadcast them, whatever it
did with the Buffer first. What the step protects is S1: a resuming stream
can register after the broadcast and plan before the late append, so the
event is neither replayed nor sent (29 states). S6 as the plan defined it
(live frames only, after the replay) is guarded by the single Consumer and
FIFO mailboxes rather than by any of the seven steps. A stronger S6 that also
orders replayed frames against live ones would catch F2 (the stream reads
B3, A3, B3), but it was not added in this round.

## Findings

Three real findings: the two the design expected (F1, F2), and one it did
not (F3). None is fixed here (`lib/` is out of scope for this round); each is
reported for the maintainer to decide on, and has its own issue
([#211](https://github.com/milmazz/bier/issues/211),
[#212](https://github.com/milmazz/bier/issues/212),
[#213](https://github.com/milmazz/bier/issues/213)). Every
other counterexample in the Results table is one of these three: each was
read step by step (`scripts/tlc_trace.py`) before anything in the model
changed.

### F1. A client can bootstrap before its stream is registered (S1)

Issue: [#211](https://github.com/milmazz/bier/issues/211).

**Property:** S1, no silent gap. **Configurations:** every as-is
configuration fails S1 on it first, all seven (15 to 17 states; see the
Results table). In `wf_subs` the missed broadcast is half of a two-table
transaction, so the client even holds B2 without A2. With
`register_before_preamble` alone (`wf_core_register`) S1 passes.

The design anticipated this window (`bootstrapBeforeRegisterTest`): the
guide defines the re-bootstrap after a reset but not the first one, and
`stream/6` sends the 200 and the preamble before it registers. TLC's
shortest trace (`wf_core`, table `B`):

| # | Model step | Elixir |
|---|---|---|
| 1 | `subConnectOf(s1, {B})` | `lib/bier/events.ex` `stream/6`: `send_chunked(200)`, then `chunk(conn, SSE.preamble())` (lines 332–334). The client sees the stream open. |
| 2 | `conConnect` | `lib/bier/wal/consumer.ex` `handle_connect/1`: IDENTIFY_SYSTEM, then CREATE_REPLICATION_SLOT is sent. |
| 3 | `cliBootstrap(s1)` | The client's bootstrapping `GET /B`: its snapshot holds nothing yet. |
| 4 | `dbCommitOf(B1)` | A commit to `B`, before the slot's consistent point: never on the feed. |
| 5 | `conSlotOk` | `consumer.ex` `handle_result/2` (line 271): the slot exists, the stream starts after B1; `Buffer.new_generation/2` (line 281). |
| 6 | `dbCommitOf(B2)` | A second commit to `B`. |
| 7 | `conAnnounceRestart` | `consumer.ex` lines 283–284: `Events.table_subscribers/1` finds nobody, so no `stream_restarted` is sent. The stream from step 1 is not registered yet. |
| 8 | `conTakeTx` | `handle_event/2` for the commit, `deliver/4` → `retain/2` → `Buffer.append/2`. |
| 9 | `subRegister(s1)` | `events.ex` line 338: `Registry.register_table/3`. |
| 10–11 | `bufInsertNext`, `conBroadcastNext` | `Buffer.handle_call({:append, …})` inserts B2; `deliver/4` broadcasts it, now to s1. |
| 12–14 | `subReadEpoch`, `subCheckFlag`, `subReceive` | `events.ex` line 348 `wal_epoch/2`, line 362 the flag, `resume/3` with no `Last-Event-ID` → `loop/6` → `deliver_wal_event/7` writes B2. |

The client now holds its bootstrap and B2, and never hears of B1, which was
committed after its bootstrap: a silent gap. The restart announcement is
not the only thing it misses: any commit broadcast between step 1 and step 9
skips the stream the same way, and the client has no cursor from which a
resume could recover it.

**How narrow.** On the server, steps 1 and 9 are a few function calls apart
in one process (`chunk/2`, `schedule_token_expiry/1`, `register_table/3`),
so for a client that waits for the stream to open before it bootstraps,
the window is the time it takes the client to see the 200 and finish its
`GET` while the stream process has not yet run three calls: in practice only
when the BEAM deschedules that process, or the preamble chunk stalls. It is
wide open for a client that bootstraps *before* opening the stream, which the
guide does not forbid. **Seam for an ExUnit reproduction:** commit between
the preamble and `register_table/3` — there is no hook there today, so it
needs either a test-only pause or a client that bootstraps first (the
second is reproducible now, with a commit between the bootstrap `GET` and
the stream request).

### F2. A resume can replay half of a multi-table transaction (S1, S2b)

Issue: [#212](https://github.com/milmazz/bier/issues/212).

**Property:** S2b (replay is prefix-closed) and S1. **Configurations:**
`wf_txs` fails S2b (28 states, 33 s); `wf_txs_atomic` fails S1 (24 states,
30 s) with the design's own repair on; S2a passes on every configuration,
as the design predicted: the second plan call sees nothing wrong, because
nothing was evicted. This is the design's "suspect to settle first",
confirmed.

TLC's shortest S2b trace (`wf_txs`; the subscription is on `A` and `B`,
the third transaction writes `A3` then `B3`):

| # | Model step | Elixir |
|---|---|---|
| 1–16 | B1 commits before the slot exists; A2 and {A3, B3} commit after; the Consumer streams A2, s1 (on `A` and `B`) receives it live, then disconnects | `stream/6`, `loop/6`; the client's `Last-Event-ID` is A2's cursor |
| 17–21 | `subConnectOf`, `subRegister`, `subReadEpoch`, `subCheckFlag`, `subReadGeneration` | the reconnect: `stream/6` up to `resume/3` → `replay/4` → `replay_from_buffer/4`, `Buffer.generation/1` |
| 22 | `subPlan(s1)` | `lib/bier/wal/buffer.ex` `replay_after/5` (line 110): the first `replay_plan` call (line 213) says the cursor can be served |
| 23 | `conTakeTx` | the Consumer starts `Buffer.append/2` for {A3, B3} |
| 24 | `subTraverseNext(s1)` | `traverse/4` (line 135) → `collect_after/4` (line 351) on table A, from ETS in the stream's process: nothing after A2 yet |
| 25–26 | `bufInsertNext` ×2 | `handle_call({:append, …})` (line 187–191): `:ets.insert` of A3, then of B3 |
| 27 | `subTraverseNext(s1)` | `collect_after/4` on table B: B3 |
| 28 | `subReplan(s1)` | the second `replay_plan` call: nothing evicted, nothing dropped, same generation → `{:ok, [B3]}` |

The stream then writes B3 (id `3.1`), and A3 and B3 arrive live from the
mailbox, because the stream registered before it replayed: the client reads
B3, A3, B3. That already breaks the guide's "in-order … while connected"
(S6 as the plan defined it compares live frames only and does not see it).
If the connection drops after the first B3 — or the client dedupes by
"highest id seen" — its `Last-Event-ID` is `3.1`, a resume replays strictly
after it, and A3 (`3.0`) is never delivered: a silent gap.

The design's repair (`atomic_append`, a transaction's entries visible in one
step) does not close it. The traversal reads table A before the whole append
and table B after it, so `wf_txs_atomic` tears the same transaction in a
24-state trace; `crossTxTornReplayTest` tears two consecutive transactions
the same way. What closes it in the model is bounding the replay by what the
Buffer held at the first plan call (`snapshot_replay`): everything after that
was appended after registration and arrives live, in order.

**How narrow.** It needs a resume (a reconnect with `Last-Event-ID`) on two
or more tables, concurrent with the append of a transaction that touches two
of them, with the stream's traversal crossing between those tables while the
Buffer inserts. The inserts are microseconds apart, but `collect_after/4`
over a full ring (`events_buffer_size`, default 1024 entries per table) takes
longer, which widens the window on busy tables; and many clients resume at
once after any blip, so the race gets many tries. **Seam for an ExUnit
reproduction:** yes: `Bier.Wal.Buffer` can be driven directly
(`append/2` from one process, `replay_after/5` from another), but hitting
the window deterministically needs a pause between `traverse/4`'s tables or
between two inserts, which the code does not offer; a statistical test
(many concurrent appends and replays, assert prefix-closure) is possible
today.

### F3. A frame's id can carry the wrong epoch, or none (S3)

Issue: [#213](https://github.com/milmazz/bier/issues/213).

Not expected going in. **Property:** S3, epochs match. **Configurations:**
`wf_restarts` (17 states, 45 s), `wf_crash` (14 states, 11 s), `wf_env`
(15 states), `wf_faults` (14 states, the `wf_crash` shape) and `wf_subs`
(14 states, the `wf_env` shape): three shapes of one cause. The assumed
repair is `event_epoch`.

An event message (`{:bier_wal_event, table_key, cursor, event}`,
`lib/bier/wal/consumer.ex` line 490) carries no epoch. The stream renders
the id with whatever epoch it holds when it writes the frame
(`Cursor.encode(cursor, sub.epoch)`, `lib/bier/events.ex` line 690), and it
refreshes that epoch only at two points: after registering (line 348), and
on each `stream_restarted` (`deliver_reset/7`, line 642). An event that is
already in its mailbox when either read sees a newer epoch is stamped with
the newer one. TLC's shortest trace:

| # | Model step | Elixir |
|---|---|---|
| 1–8 | `conConnect`, `conSlotOk`, B1 commits, `subConnectOf(s1, {B})`, `conAnnounceRestart`, `conTakeTx`, `bufInsertNext` | the Consumer streams on timeline 1 and appends B1; a stream for `B` has sent its preamble |
| 9 | `subRegister(s1)` | `events.ex` line 338 |
| 10 | `conBroadcastNext` | B1 (timeline 1) lands in the stream's mailbox |
| 11–12 | `conDisconnect`, `dbFailoverOf(2)` | the replication connection drops; a standby is promoted (timeline 2) |
| 13–14 | `conConnect`, `conSlotOk` | `consumer.ex` `handle_result/2`: a new slot, `Buffer.new_generation/2` sets the Buffer's epoch to timeline 2 (line 281); the announcement (line 283) has not run yet |
| 15–16 | `subReadEpoch`, `subCheckFlag` | `wal_epoch/2` (line 348) reads timeline 2 |
| 17 | `subReceive` | `deliver_wal_event/7` writes B1 with id `<B1's LSN>@<timeline 2>` |

The `stream_restarted` that follows tells a contract-following client to
drop that id, so the client is safe if the reset reaches it. If the
connection drops between the frame and the reset, the client resumes with
an old-timeline position labelled as the new timeline: the Buffer then
judges it by position alone on the new timeline (`replay_plan`'s epoch check
passes), and after a failover that reused LSNs (the case the epoch exists
for) that can skip or misplace new-timeline events.

The second shape (`wf_crash`): the stream reads the epoch while the Buffer is
dead (`bufCrash` before `subReadEpoch`), `wal_epoch/2` catches the exit and
returns `nil` (line 448), and the event already in the mailbox (A1, streamed
before the crash) goes out with an id that has no epoch suffix at all. The
guide says such a cursor "resumes by position alone … without that check":
the protection the epoch was added for is off for that id. The Buffer's
restart restarts the Consumer (`:rest_for_one`), whose `stream_restarted`
then re-reads the epoch, so again a client is exposed only if it disconnects
before that reset is written. `wf_env` (15 states, 15 s) reaches the same
`nil` through a give-up: the WAL supervisor has stopped the Buffer, the
Watcher has not set the flag yet, and the stream writes its queued event
without an epoch before `feed_stopped` closes it. That one is benign while
the feed stays stopped (every resume is refused with `BIER004`); the id
outlives an instance restart, though, and is then judged by position alone.

**How narrow.** In the shortest `wf_restarts` trace the whole failover and reconnect
(backoff, IDENTIFY_SYSTEM, CREATE_REPLICATION_SLOT) lands between two
adjacent lines of `stream/6`: practically unreachable. The same shape is
wider with a lagging stream (by reading, not run as its own trace): a stream
whose mailbox still holds an older restart's `stream_restarted` followed by
that stream's events re-reads the epoch at the reset (line 642), and if a
second restart onto a new timeline has happened meanwhile, the events behind
the reset are stamped with the new timeline. It still needs a failover, a
backed-up stream, and a disconnect before the second reset is written.
The `nil` shape needs the stream to read the epoch in the moment between a
Buffer crash and its restart, with an event for it already queued: narrow,
but a Buffer that crashes repeatedly reopens it each time.
**Seam for an ExUnit reproduction:** yes, without timing: send a stream
process a `{:bier_wal_event, …}` after moving the Buffer to a new epoch with
`Buffer.new_generation/2`, and read the frame's id.

## Model corrections

Places where the plan (or the design) and the code disagreed. The code won
each time; the model follows the code.

| Plan or design said | The code does | Where |
|---|---|---|
| The Consumer can disconnect at any point. | `handle_disconnect/1` runs between callbacks only: while the slot is being created or while streaming, never in the middle of `handle_result/2` (bump, announce) or of a commit's delivery. A crash can still land anywhere (`conCrash`). | `lib/bier/wal/consumer.ex` |
| The stream starts at the announcement of the restart. | It starts at the slot's consistent point, which is the moment `CREATE_REPLICATION_SLOT` returns, before `Buffer.new_generation/2` and the announcement. `consumer.next` is set in `conSlotOk`. | `consumer.ex` `handle_result/2` |
| A Buffer crash takes the Consumer with it in one step. | `:rest_for_one` restarts the Consumer when the Buffer restarts, but the Consumer can run on between the crash and the restart, so an `append/2` that finds the Buffer dead is reachable. `bufCrash` and `bufRestart` are separate steps, and `conAppendFailed` (the `catch :exit` in `retain/2`) is modelled. | `lib/bier/wal/supervisor.ex`, `consumer.ex` `retain/2` |
| A restarted Buffer resumes its generation. | `Buffer.init/1` starts at generation 0 with epoch `nil`; the restarted Consumer's `new_generation/2` moves it on. | `lib/bier/wal/buffer.ex` |
| A client reconnecting reuses its stream. | Every reconnect is a new request, served by a new process (an HTTP/1.1 stream is also sent with `Connection: close`). The model gives each stream an incarnation (`inc`), and the Watcher's `feed_stopped` sends to an old incarnation are dropped, as sends to a dead pid are. | `lib/bier/events.ex` |
| The client reconnects with the id of the last frame it received. | So it does, but after a `bier:reset` the contract is to drop `Last-Event-ID` and re-bootstrap, and a reconnect with no id starts at the live head. The model clears `lastId` on a reset and marks a client that reconnects without an id as needing a bootstrap. | `docs/guides/realtime_events.md`, "Resume and reset" |
| A client may reconnect at any time. | While the feed is stopped, every `table=` request is refused with 503 `BIER004` before a stream exists. `subConnect` is disabled while `feedStopped`. | `events.ex` `feed_available/2` |
| `replay_after` reads the Buffer through the Buffer. | Only the two plan calls go through the Buffer; `traverse/4` reads the ETS tables directly in the subscriber's process while the Buffer may be inserting. This is what makes the torn replay possible. | `buffer.ex` `replay_after/5`, `traverse/4` |
| One assumed repair for the torn replay: a transaction's entries become visible in one step. | Not enough. The traversal itself spans the whole append (table A read before it, table B after), so the replay can still hold the second half of a transaction without the first, and two consecutive transactions can tear the same way. `wf_txs_atomic` fails S1 with a 24-state trace. A second switch, `snapshot_replay`, was added; see "Assumed repairs". | `buffer.ex` `traverse/4` |
| Order by cursor. | LSNs can repeat across epochs (a standby that was behind). S1 and S6 compare events by commit order instead. | `lib/bier/wal/cursor.ex` |
| Failover at any time. | A promotion or a cutover drops the replication connection, so `dbFailoverOf` happens only while the Consumer is disconnected, and it may move the LSN back. | — |
| `wal_feed_tiny` for the scenario tests, 23 tests. | The tests use their own instance (3 transactions, ring limit 2, 2 restarts, 2 epochs), large enough for every scenario, and there are 24: `crossTxTornReplayTest` pins the two-transaction tear that `atomic_append` does not cover. | `wal_feed_test.qnt` |
| Witnesses checked with the simulator. | The simulator does not backtrack on `nondet`, and environment events (a give-up, a server close) fire early in random runs, so it reached none of the witnesses. They are checked with TLC (`not(w_…)` as an invariant), which is exhaustive. | — |
| `noDeadlockBeforeQuiescence` as an invariant. | `quint verify --invariant` cannot ask whether an action is enabled, and Quint's TLC backend always passes `-deadlock`. The model adds `idleAtQuiescence` (a stutter enabled only at rest) and TLC runs on the generated TLA+ with deadlock checking on: a deadlock is then exactly a stuck state before quiescence. | `scripts/export_tla.py` |

## Assumed repairs

Each switch in `REPAIRS` assumes the simplest abstract repair of one
finding, so that the other properties can still be checked past it. **A
switch is a modelling device. It does not choose the fix for `lib/`**, and
none of them says how the Elixir should change.

| Switch | Finding | What the model assumes |
|---|---|---|
| `register_before_preamble` | F1, bootstrap before register | A stream registers for its tables in the same step that sends the 200 and the preamble, so a client cannot see the stream open before the stream would receive a broadcast. |
| `snapshot_replay` | F2, torn multi-table replay | The replay returns only entries up to the newest one the Buffer held at the first plan call. Everything appended after that was appended after the stream registered, so it arrives live, in order. |
| `event_epoch` | F3, an event stamped with a newer epoch | An event frame's id carries the epoch the event was produced in, not the subscriber's current view of the Buffer's epoch. |
| `atomic_append` | F2 (insufficient on its own) | A transaction's entries become visible to readers in one step: the repair the design proposed. Kept so that `wf_txs_atomic` can show it does not close F2. |

"Repaired" in the Results means `REPAIRS = Set("snapshot_replay",
"register_before_preamble", "event_epoch")`. The mutation checks run on the
repaired design without `event_epoch`: with it, S3 holds by construction, and
S3 is the property `reset_before_bump` has to break.
