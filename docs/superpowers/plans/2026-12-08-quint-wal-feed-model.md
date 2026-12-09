# Quint Model of the WAL Change Feed Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Quint model of bier's WAL change feed whose safety and liveness properties are checked exhaustively at small bounds, with every counterexample triaged against the Elixir.

**Architecture:** One parameterised Quint module holds the state machine (Database, Consumer, Buffer, Subscribers, Watcher, Clients) with shared variables for ETS, the registry and the feed flag. Scenario tests (`run` definitions) pin each process's behaviour as it is added; invariants, witnesses and temporal properties sit in the same module; small-bound instances are what the simulator and TLC run. Design breaks ("mutations") and assumed repairs are constants of the module, so one model serves every check.

**Tech Stack:** Quint (npm `@informalsystems/quint`, pinned exactly), its simulator, TLC through `quint verify --backend=tlc`, a JVM (Temurin 21 via mise), Node (via mise).

**Spec:** `docs/superpowers/specs/2026-12-08-quint-wal-feed-model-design.md`. Read it first; this plan argues from it.

## Global Constraints

- Nothing under `lib/`, `test/` or `spec/` is created or edited. A real finding is reported, never fixed here.
- Everything lives in `formal/`, plus `mise.toml`, `.gitignore`, and this plan's results in `formal/README.md`.
- Quint is not a Mix dependency. `mix.exs`, `mix.lock`, `mix precommit` and `.github/workflows/` are not touched.
- The working tree has unrelated uncommitted edits to `README.md`, `docs/tutorials/authentication.md` and `lib/bier.ex`. Never stage them: every commit uses explicit paths. Work on a branch named `formal/quint-wal-feed` cut from `main`.
- Commits are SSH-signed. Run `ssh-add -l` before the first commit; if no key is listed, stop and ask the maintainer to load one.
- Every action in the model carries a comment naming the Elixir file and function it stands for.
- A counterexample is triaged against the code before the model is changed. The triage note goes in `formal/README.md` under "Findings" or "Model corrections".
- No GitHub issue is filed without the maintainer saying so.
- Model step rule (from the spec): one step is one thing another process could observe or interleave with.

## Review Focus

1. **A property that passes because nothing happens.** Each witness in Task 6 must be reachable; a `quint verify` run that passes while a witness is unreachable is not a result. Test: Task 6, Step 3.
2. **Exhaustive runs that never finish.** A reasonable person expects the README to say what bounds were actually checked. Test: Task 6, Step 5 records wall time and state count, and lowers bounds by the stated order if a run exceeds 30 minutes.
3. **Deadlock mistaken for success.** If every process is stuck, safety holds trivially and liveness is vacuous. Test: Task 8, Step 1 adds `noDeadlockBeforeQuiescence`.
4. **A reused subscriber slot inheriting the previous stream's mail.** `release/1` unregisters and drains; a model that forgets either reports false duplicates or false gaps on reconnect. Test: Task 4, `reconnectStartsWithEmptyMailboxTest`.
5. **The Buffer dying while a replay is in flight.** The code degrades to `stream_restarted`; a model that lets the traversal continue on a dead table invents findings. Test: Task 4, `bufferCrashDuringReplayResetsTest`.

---

## File Structure

| File | Responsibility |
|---|---|
| `formal/package.json` | Pins Quint; npm scripts `typecheck`, `test`, `simulate`, `verify`, `verify:liveness`. |
| `formal/toy_liveness.qnt` | Ten-line specification used once, to prove the TLC backend checks a temporal property under weak fairness. Kept as the tooling smoke test. |
| `formal/wal_feed.qnt` | Module `wal_feed` (constants, types, state, actions, properties, witnesses) and the instance modules `wal_feed_small` and `wal_feed_tiny`. |
| `formal/wal_feed_test.qnt` | Module `wal_feed_test`: scenario `run` tests against `wal_feed_tiny`. If Quint refuses state variables across files, move these runs to the bottom of `wal_feed.qnt` and delete this file. |
| `formal/README.md` | How to install and run, action-to-code map, what is left out, bounds checked, results table, findings, model corrections. |
| `mise.toml` | Gains `node` and `java`. |
| `.gitignore` | Gains `formal/node_modules/`, `formal/_apalache-out/`, `formal/traces/`, `formal/states/`. |

### Names every task shares

Constants of `wal_feed`:

```
const TABLES: Set[str]          // e.g. Set("A", "B")
const SUBS: Set[str]            // subscriber slots, one client each
const MAX_TXS: int              // commits the Database may make
const MAX_TX_EVENTS: int        // events per transaction, each on a table
const RING_LIMIT: int           // events_buffer_size
const MAX_RESTARTS: int         // consumer disconnects + crashes
const MAX_BUFFER_CRASHES: int
const MAX_RECONNECTS: int       // per client
const EPOCHS: Set[int]          // e.g. Set(1, 2)
const MUTATION: str             // "none" or one name from Task 7
const REPAIRS: Set[str]         // subset of Set("atomic_append", "register_before_preamble")
```

Types:

```
type Cursor = { lsn: int, seq: int }
type Event  = { cursor: Cursor, table: str, epoch: int }
type Tx     = { lsn: int, events: List[Event], oversized: bool }
type Oldest = NoRecord | Wrapped | At(Cursor)
type Msg    = WalEvent(Event) | Reset(str) | FeedStopped
type Frame  = EventFrame({ event: Event, stampedEpoch: int }) | ResetFrame(str) | ClosedFrame(str)
```

State variables: `db`, `consumer`, `buffer`, `registry`, `feedStopped`, `walSup`, `watcher`, `subs`, `clients`, `ghost`. Their record fields are fixed in the task that introduces them.

`instances`:

- `wal_feed_tiny`: 2 tables, 1 subscriber, `MAX_TXS=2`, `MAX_TX_EVENTS=2`, `RING_LIMIT=1`, 1 restart, 1 buffer crash, 1 reconnect, `EPOCHS=Set(1)`, `MUTATION="none"`, `REPAIRS=Set()`.
- `wal_feed_small`: 2 tables, 2 subscribers, `MAX_TXS=3`, `MAX_TX_EVENTS=2`, `RING_LIMIT=2`, 2 restarts, 1 buffer crash, 2 reconnects, `EPOCHS=Set(1, 2)`, `MUTATION="none"`, `REPAIRS=Set()`.

---

### Task 1: Tooling, and proof that TLC checks liveness

**Files:**
- Create: `formal/package.json`, `formal/toy_liveness.qnt`, `formal/README.md`
- Modify: `mise.toml`, `.gitignore`

**Interfaces:**
- Produces: `npm run typecheck|test|simulate|verify|verify:liveness` inside `formal/`; a "Tooling" section in the README stating which liveness route works (`tlc-backend`, `tla-export`, or `none`). Task 8 reads that line.

- [ ] **Step 1: Branch and check signing**

Run: `git switch -c formal/quint-wal-feed`, then `ssh-add -l`.
Expected: a key is listed. If not, stop and ask.

- [ ] **Step 2: Pin the runtimes**

Run: `mise use node@26` and `mise use java@temurin-21`, then `java -version`.
Expected: `mise.toml` has `node` and `java` lines beside `elixir` and `erlang`; `java -version` prints a 21.x Temurin build.

- [ ] **Step 3: Pin Quint**

Create `formal/package.json` with `"private": true`, a `devDependencies` entry for `@informalsystems/quint` at the exact latest version (`npm view @informalsystems/quint version`; no `^`), and scripts that call `quint` on `wal_feed.qnt` (filled in as later tasks need them). Run `npm install` in `formal/`.
Expected: `npx quint --version` prints the pinned version.

- [ ] **Step 4: Write the failing liveness smoke test**

`formal/toy_liveness.qnt`, module `toy_liveness`: one variable `x: int`, `init` sets 0, `step` is either "increment while `x < 3`" or "stutter", a temporal property `reachesThree = eventually(x == 3)`, and a second definition `fairReachesThree` that states the same under weak fairness of the increment action.

Run: `npx quint verify toy_liveness.qnt --temporal=reachesThree --backend=tlc`
Expected: FAIL, with a stuttering counterexample. This proves the backend really checks temporal properties.

- [ ] **Step 5: Make it pass under fairness**

Run: `npx quint verify toy_liveness.qnt --temporal=fairReachesThree --backend=tlc`
Expected: PASS. If the backend rejects the fairness operator or does not download TLC by itself, try in order: (a) `npx quint compile --target=tlaplus toy_liveness.qnt`, add `WF_vars` by hand in a `.cfg`/wrapper and run `tla2tools.jar` directly; (b) record `none`. Write the route that worked into the README's "Tooling" section in one line, with the exact command.

- [ ] **Step 6: Ignore generated files and commit**

Add the four `.gitignore` lines from the File Structure table.

```bash
git add mise.toml .gitignore formal/package.json formal/package-lock.json formal/toy_liveness.qnt formal/README.md \
  docs/superpowers/specs/2026-12-08-quint-wal-feed-model-design.md docs/superpowers/plans/2026-12-08-quint-wal-feed-model.md
git commit -m "chore(formal): pin Quint and a JVM, prove the TLC backend checks liveness"
```

---

### Task 2: Database and Buffer

**Files:**
- Create: `formal/wal_feed.qnt`, `formal/wal_feed_test.qnt`
- Modify: `formal/package.json` (scripts `typecheck`, `test`)

**Interfaces:**
- Produces, in `wal_feed`:
  - `db: { log: List[Tx], epoch: int }`
  - `buffer: { alive: bool, generation: int, epoch: int, floor: Oldest, ring: Set[Event], oldest: str -> Oldest, inserting: List[Event], crashes: int }`. `ring` is what readers see; `inserting` holds the entries of an append still being written.
  - actions `dbCommit`, `dbFailover`, `bufNewGeneration(epoch)`, `bufAppendStart(events)`, `bufInsertNext`, `bufDrop(tables)`, `bufCrash`, `bufRestart`
  - pure functions `cursorLt(a, b): bool`, `replayPlan(buf, tables, cursor, epoch, generation): PlanResult` with `type PlanResult = PlanOk | PlanReset(str)`, `entriesAfter(buf, table, cursor): List[Event]`
  - invariants `ringWithinLimit`, `oldestConsistent`

Behaviour to copy from `lib/bier/wal/buffer.ex`, exactly:
- `bufNewGeneration`: empties `ring`, `generation + 1`, sets `epoch`, `floor = NoRecord` (the code's `:unanchored`), clears `oldest`.
- Append inserts one entry per `bufInsertNext` step, unless `REPAIRS.contains("atomic_append")`, in which case `bufAppendStart` inserts them all in its own step. Each insert anchors `floor` if `NoRecord`, restores a `Wrapped` `oldest` to this cursor, then evicts the table's lowest cursor when its count exceeds `RING_LIMIT`, setting `oldest` to `At(next survivor)` or `Wrapped`.
- No other Buffer call is served while `inserting` is non-empty (the GenServer is inside `handle_call`).
- `replayPlan`: `PlanReset("stream_restarted")` when the generation differs, or both epochs are known and differ, or the floor is `NoRecord`, or the cursor is below the floor; else `PlanReset("history_evicted")` when any table is `Wrapped` or its `At(c)` is above the cursor; else `PlanOk`.
- The relation-change path (`intern_relation`) is modelled as `bufDrop` happening at any time; column lists are not in the model.

- [ ] **Step 1: Write the failing scenario tests** in `wal_feed_test.qnt`

```
run appendThenEvictTest          // 2 single-event txs on "A" with RING_LIMIT=1:
                                 //   ring has only the 2nd; oldest("A") == At(2nd cursor)
run floorAnchorsOnFirstAppendTest// after bufNewGeneration floor == NoRecord;
                                 //   after first insert floor == At(that cursor)
run planResetsBelowFloorTest     // replayPlan with a cursor below floor
                                 //   == PlanReset("stream_restarted")
run planResetsWhenWrappedTest    // after bufDrop(Set("A")), replayPlan for "A"
                                 //   == PlanReset("history_evicted")
run planResetsOtherEpochTest     // buffer epoch 2, cursor epoch 1
                                 //   == PlanReset("stream_restarted")
run tornInsertVisibleTest        // tx with event 0 on "A", event 1 on "B": after one
                                 //   bufInsertNext, ring has event 0 only and inserting has 1 left
```

- [ ] **Step 2: Run them to see them fail**

Run: `npm test` (script: `quint test wal_feed_test.qnt --main=wal_feed_test`)
Expected: FAIL, names not defined.

- [ ] **Step 3: Write the constants, types, `db`, `buffer`, the eight actions and three pure functions** in `wal_feed.qnt`, plus `init` and a `step` that is the nondeterministic choice of the actions so far. Add the two instance modules.

- [ ] **Step 4: Run tests and typecheck**

Run: `npm run typecheck && npm test`
Expected: PASS, 6 tests.

- [ ] **Step 5: Simulate the two invariants**

Run: `npx quint run wal_feed.qnt --main=wal_feed_small --invariant=ringWithinLimit --max-samples=5000` and the same for `oldestConsistent` (every `At(c)` names the lowest cursor of its table in `ring`).
Expected: no violation.

- [ ] **Step 6: Commit**

```bash
git add formal/wal_feed.qnt formal/wal_feed_test.qnt formal/package.json
git commit -m "feat(formal): model the database log and Bier.Wal.Buffer"
```

---

### Task 3: Consumer

**Files:**
- Modify: `formal/wal_feed.qnt`, `formal/wal_feed_test.qnt`

**Interfaces:**
- Consumes: Task 2's Buffer actions and `db`.
- Produces:
  - `consumer: { phase: str, epoch: int, next: int, pending: List[Msg], pendingTables: Set[str], restarts: int }` with `phase` one of `"disconnected" | "identifying" | "creating_slot" | "bumped" | "streaming" | "appending" | "broadcasting"`. `next` indexes `db.log`.
  - `registry: Set[{ sub: str, table: str }]`
  - `ghost: { bumps: int, resets: int, failedAttempts: int, ... }` (later tasks add fields)
  - actions `conConnect`, `conIdentify`, `conSlotFail`, `conSlotOk`, `conAnnounceRestart`, `conTakeTx`, `conAppendDone`, `conAppendFailed`, `conBroadcastNext`, `conDisconnect`, `conCrash`
  - invariant `s5_resetsFollowRestarts`: `ghost.resets <= ghost.bumps` and a failed attempt changes neither.

Behaviour to copy from `lib/bier/wal/consumer.ex`:
- `conSlotOk` calls `bufNewGeneration(consumer.epoch)` and moves to `"bumped"`; `conAnnounceRestart` then puts `Reset("stream_restarted")` in the mailbox of every subscriber in `registry` at that moment and sets `next` to `length(db.log)` (a temporary slot starts at the current LSN). Under `MUTATION == "reset_before_bump"` the two happen in the other order; under `"reset_per_attempt"` `conSlotFail` also bumps and announces.
- `conTakeTx` on a normal tx: start the Buffer append, then on `conAppendDone` queue one `WalEvent` per event for the subscribers registered on that event's table **looked up when each broadcast step runs**. Under `MUTATION == "broadcast_before_append"` broadcast first.
- `conAppendFailed` (Buffer dead): queue `Reset("history_evicted")` for the tx's tables, then the live events as usual.
- Oversized tx: `bufDrop` its tables, then `Reset("transaction_too_large")` to their subscribers, no events.
- `conDisconnect` and `conCrash` are enabled in every phase, bounded by `MAX_RESTARTS`, and discard `pending`. `conCrash` does not touch the Buffer; `bufCrash` (Task 2) forces `conCrash` with it (`:rest_for_one`).

- [ ] **Step 1: Write the failing scenario tests**

```
run slotFailureAnnouncesNothingTest   // conSlotFail twice: ghost.bumps == 0, ghost.resets == 0
run restartBumpsThenAnnouncesTest     // conSlotOk then conAnnounceRestart:
                                      //   buffer.generation == 1, ghost.resets == 1
run commitsWhileDownAreSkippedTest    // dbCommit while "disconnected", then connect..slotOk..announce:
                                      //   consumer.next == 1 and ring is empty
run oversizedTxDropsAndResetsTest     // buffer.oldest for its tables == Wrapped, no WalEvent queued
run crashBetweenBumpAndAnnounceTest   // conSlotOk, conCrash: ghost.bumps == 1, ghost.resets == 0
```

- [ ] **Step 2: Run to see them fail** — `npm test`, expected FAIL on undefined names.
- [ ] **Step 3: Write `consumer`, `registry`, `ghost`, the eleven actions and `s5_resetsFollowRestarts`; extend `step`.**
- [ ] **Step 4: Run** `npm run typecheck && npm test` — expected PASS, 11 tests.
- [ ] **Step 5: Simulate** `--invariant=s5_resetsFollowRestarts --max-samples=10000` on `wal_feed_small` — expected no violation.
- [ ] **Step 6: Commit**

```bash
git add formal/wal_feed.qnt formal/wal_feed_test.qnt
git commit -m "feat(formal): model Bier.Wal.Consumer's stream lifecycle and delivery"
```

---

### Task 4: Subscriber and Client

**Files:**
- Modify: `formal/wal_feed.qnt`, `formal/wal_feed_test.qnt`

**Interfaces:**
- Consumes: `registry`, `buffer`, `replayPlan`, `entriesAfter`, `feedStopped`.
- Produces:
  - `subs: str -> { pc: str, tables: Set[str], mailbox: List[Msg], epoch: int, generation: int, resume: Option[{cursor: Cursor, epoch: int}], todo: List[str], replayed: List[Event], replayDone: bool }` with `pc` one of `"idle" | "preamble_sent" | "registered" | "epoch_read" | "flag_checked" | "generation_read" | "planned" | "traversing" | "replanned" | "writing_replay" | "live" | "ended"`.
  - `clients: str -> { connected: bool, bootstrapAt: int, needsBootstrap: bool, received: Set[Cursor], frames: List[Frame], lastId: Option[{cursor: Cursor, epoch: int}], reconnects: int }`. `bootstrapAt` is `length(db.log)` at the client's last `GET`; `-1` before the first.
  - subscriber actions `subConnect(s, tables)`, `subRegister`, `subReadEpoch`, `subCheckFlag`, `subReadGeneration`, `subPlan`, `subTraverseNext`, `subReplan`, `subWriteReplayNext`, `subReceive`, `subServerClose`, `subRelease`
  - client actions `cliBootstrap(s)`, `cliDisconnect(s)`
  - helper `deliver(s, frame)`: appends to `clients.get(s).frames`, adds an `EventFrame`'s cursor to `received`, sets `lastId`; a `ResetFrame` clears `received` and sets `needsBootstrap`.

Behaviour to copy from `lib/bier/events.ex` (`stream/6`, `resume/3`, `replay/4`, `loop/6`, `release/1`) and `Buffer.replay_after/5`:
- `subConnect` picks a non-empty subset of `TABLES`, uses `clients.lastId` as `resume` when reconnecting, and lands on `"preamble_sent"` (the 200 is out). With `REPAIRS.contains("register_before_preamble")` it registers in the same step. With `MUTATION == "replay_before_register"` registration moves to after `subWriteReplayNext` finishes.
- `subCheckFlag`: `feedStopped` true ends the stream with `ClosedFrame("feed_stopped")`. Skipped under `MUTATION == "skip_post_register_check"`.
- No `resume`: go straight to `"live"`.
- `subPlan` and `subReplan` evaluate `replayPlan` against the Buffer **as it is at that step**; a dead Buffer gives `PlanReset("stream_restarted")`. A reset writes `ResetFrame(reason)` and goes `"live"`. `subReplan` is skipped under `MUTATION == "no_second_plan"`.
- `subTraverseNext` reads one table's `entriesAfter` from `buffer.ring` per step; a dead Buffer aborts to `ResetFrame("stream_restarted")`. After the last table, `replayed` is sorted by cursor.
- `subWriteReplayNext` delivers one replayed frame per step with `sub.epoch`.
- `subReceive` pops the mailbox head: `WalEvent` for a subscribed table is delivered with `sub.epoch`, others dropped; `Reset("stream_restarted")` re-reads the Buffer epoch then delivers the reset; other resets are delivered; `FeedStopped` delivers `ClosedFrame("feed_stopped")` and ends.
- `subServerClose` (token expiry, revocation, overload) and `cliDisconnect` are enabled in every non-idle `pc`. Every ending goes through `subRelease`: unregister all tables, empty the mailbox, `pc = "idle"`.
- `cliBootstrap` is enabled when the client is connected and (`bootstrapAt == -1` or `needsBootstrap`), at any `pc` from `"preamble_sent"` on. It sets `bootstrapAt = length(db.log)` and clears `needsBootstrap`.

- [ ] **Step 1: Write the failing scenario tests**

```
run liveDeliveryInOrderTest             // register, 2 commits on "A": frames are the 2 events in cursor order
run resumeReplaysAfterCursorTest        // 3 events, reconnect with lastId = 1st: replayed == [2nd, 3rd]
run resumeBelowFloorResetsTest          // reconnect after a consumer restart: first frame is
                                        //   ResetFrame("stream_restarted")
run evictionDuringReplayResetsTest      // eviction between subPlan and subReplan:
                                        //   ResetFrame("history_evicted"), no EventFrame
run duplicateWindowTest                 // event appended and broadcast between subRegister and subPlan:
                                        //   delivered twice, received has it once
run suspectTornReplayTest               // subscriber on A and B resuming; tx with event 0 on A, 1 on B;
                                        //   subTraverseNext(A), bufInsertNext x2, subTraverseNext(B):
                                        //   replayed == [event 1]
run bootstrapBeforeRegisterTest         // subConnect, cliBootstrap, dbCommit + full delivery, subRegister:
                                        //   that event is in no mailbox and not in received
run reconnectStartsWithEmptyMailboxTest // mail queued, cliDisconnect, subRelease, subConnect:
                                        //   mailbox == [] and registry has no entry until subRegister
run bufferCrashDuringReplayResetsTest   // bufCrash between subPlan and subTraverseNext:
                                        //   ResetFrame("stream_restarted")
```

- [ ] **Step 2: Run to see them fail** — `npm test`, expected FAIL on undefined names.
- [ ] **Step 3: Write `subs`, `clients`, `deliver`, the fourteen actions; extend `init` and `step`.**
- [ ] **Step 4: Run** `npm run typecheck && npm test` — expected PASS, 20 tests. `suspectTornReplayTest` passing means the model can express the suspect; it says nothing yet about S1.
- [ ] **Step 5: Commit**

```bash
git add formal/wal_feed.qnt formal/wal_feed_test.qnt
git commit -m "feat(formal): model the SSE subscriber's resume and loop, and a contract-following client"
```

---

### Task 5: Watcher and the give-up

**Files:**
- Modify: `formal/wal_feed.qnt`, `formal/wal_feed_test.qnt`

**Interfaces:**
- Produces:
  - `walSup: { alive: bool }`, `watcher: { phase: str, toTell: Set[str] }` with `phase` one of `"watching" | "flagged" | "announcing" | "done"`
  - actions `supGiveUp`, `watSetFlag`, `watSnapshotSubscribers`, `watTellNext`
  - invariant `s4_nobodyLeftOnStoppedFeed`

Behaviour to copy from `lib/bier/wal/supervisor.ex` and `watcher.ex`:
- `supGiveUp` is enabled once, at any time: Buffer and Consumer die for good (`buffer.alive = false`, consumer `"disconnected"` with no further `conConnect`).
- `watSetFlag` sets `feedStopped`; `watSnapshotSubscribers` reads the registry into `toTell`; `watTellNext` sends `FeedStopped` to one of them. Under `MUTATION == "announce_before_flag"` the snapshot and sends come before the flag.
- `s4_nobodyLeftOnStoppedFeed`: when `watcher.phase == "done"`, every subscriber with a registry entry either has `FeedStopped` in its mailbox, or has `pc` in `Set("registered", "epoch_read")` (its flag check is still ahead), or is past `"ended"`.

- [ ] **Step 1: Write the failing scenario tests**

```
run giveUpClosesLiveSubscriberTest     // live subscriber, supGiveUp, watcher to "done", subReceive:
                                       //   last frame == ClosedFrame("feed_stopped")
run registerAfterSnapshotSeesFlagTest  // watSetFlag, watSnapshotSubscribers, then subRegister..subCheckFlag:
                                       //   last frame == ClosedFrame("feed_stopped")
run resumeAfterGiveUpNeverTraversesTest// supGiveUp, then a resuming subscriber: no EventFrame delivered
```

- [ ] **Step 2: Run to see them fail** — `npm test`.
- [ ] **Step 3: Write the two variables, four actions and the invariant; extend `step`.**
- [ ] **Step 4: Run** `npm run typecheck && npm test` — expected PASS, 23 tests.
- [ ] **Step 5: Simulate** `--invariant=s4_nobodyLeftOnStoppedFeed --max-samples=10000` on `wal_feed_small` — expected no violation.
- [ ] **Step 6: Commit**

```bash
git add formal/wal_feed.qnt formal/wal_feed_test.qnt
git commit -m "feat(formal): model Bier.Wal.Watcher and the feed give-up"
```

---

### Task 6: Safety properties, witnesses, and the baseline exhaustive run

**Files:**
- Modify: `formal/wal_feed.qnt`, `formal/package.json` (scripts `simulate`, `verify`), `formal/README.md`

**Interfaces:**
- Produces:
  - invariants `s1_noSilentGap`, `s2a_replayHasPlannedEntries`, `s2b_replayPrefixClosed`, `s3_epochsMatch`, `s6_liveInOrder`, and `safety` = the conjunction of these with `s4_…` and `s5_…`
  - witnesses `w_replayReturnedEntries`, `w_evictionDuringReplay`, `w_restartDuringResume`, `w_giveUpDuringRegistration`, `w_clientReconnected`, `w_duplicateDelivered`
  - README sections "Results" (one row per property per configuration) and "Findings"

Definitions (the spec leaves S1's exact form to the builder; this is it):
- An event is **owed** to client `c` when its table is in `c`'s tables and its transaction's index in `db.log` is `>= c.bootstrapAt`.
- `s1_noSilentGap`: for every client with `bootstrapAt >= 0` and `not needsBootstrap`, every owed event whose cursor is below the highest cursor in `received` is itself in `received`. Oversized transactions' events are never owed.
- `s2a_…`: when a subscriber reaches `"writing_replay"`, `replayed` contains every event that was in `ring` after its cursor for its tables at its `subPlan` step (keep that set in `ghost`).
- `s2b_…`: when a subscriber reaches `"writing_replay"`, no event in `db.log` for its tables lies strictly between its resume cursor and some replayed cursor without being in `replayed`.
- `s3_epochsMatch`: for every `EventFrame` in any client's `frames`, `stampedEpoch` (the subscriber's `epoch` when it wrote the frame) equals `event.epoch` (the epoch of the stream that produced the event).
- `s6_liveInOrder`: in each client's frames since its last connect, the `EventFrame`s written after `replayDone` are in non-decreasing cursor order.
- Each witness is a state predicate; it is "reachable" when checking `not(witness)` as an invariant reports a violation.

- [ ] **Step 1: Write the invariants and witnesses.** Run `npm run typecheck`. Expected: PASS.

- [ ] **Step 2: Simulate `safety` at tiny bounds**

Run: `npx quint run wal_feed.qnt --main=wal_feed_tiny --invariant=safety --max-samples=50000 --max-steps=80`
Expected: either no violation, or a trace. Save any trace with `--out-itf=traces/baseline.itf.json` and go to Step 4.

- [ ] **Step 3: Check every witness is reachable**

For each `w_*`: `npx quint run wal_feed.qnt --main=wal_feed_small --invariant='not(w_replayReturnedEntries)' --max-samples=50000` (and so on).
Expected: a violation for each. A witness with none after 200,000 samples means the model cannot reach that situation: fix the model, not the witness.

- [ ] **Step 4: Triage each counterexample before changing anything**

For each violated property: write the shortest trace in the README as numbered model steps, then the same steps as Elixir calls (`file:function`), then one of: **model error** (say what the model got wrong, fix it, add a scenario test that pins the corrected behaviour, record it under "Model corrections") or **finding** (record under "Findings" with how narrow the window is). The two expected candidates are the torn multi-table replay (`suspectTornReplayTest`) and the bootstrap-before-register window (`bootstrapBeforeRegisterTest`).

- [ ] **Step 5: Exhaustive baseline, property by property**

Run, for each of the seven invariants separately: `npx quint verify wal_feed.qnt --main=wal_feed_small --invariant=<name> --backend=tlc`
Expected: PASS or a counterexample (triage as Step 4). Record wall time and distinct states per run in the README. If a run passes 30 minutes, lower bounds in this order and say so in the README: `MAX_RECONNECTS` 2→1, `MAX_TXS` 3→2, `SUBS` 2→1 (never below `wal_feed_tiny`).

- [ ] **Step 6: Re-run with assumed repairs for each finding**

Add instance modules `wal_feed_small_repaired` (and one per single repair) setting `REPAIRS` to the switches for the confirmed findings. Re-run Step 5's command against them for every property a finding blocked.
Expected: PASS, or a new counterexample to triage. The README's Results table gets a column per configuration, and a sentence next to each repair saying it is a modelling device, not the chosen fix.

- [ ] **Step 7: Commit**

```bash
git add formal/wal_feed.qnt formal/package.json formal/README.md
git commit -m "feat(formal): safety properties and witnesses for the WAL feed, with baseline results"
```

---

### Task 7: Mutation checks

**Files:**
- Modify: `formal/wal_feed.qnt` (instance modules only), `formal/README.md`

**Interfaces:**
- Consumes: the `MUTATION` branches written in Tasks 3 to 5, and the repaired configuration from Task 6.
- Produces: one instance module per mutation, named `wal_feed_mut_<name>`, each with the repaired `REPAIRS`; a README table "Mutation checks".

| `MUTATION` | Must violate |
|---|---|
| `no_second_plan` | `s2a_replayHasPlannedEntries` |
| `announce_before_flag` | `s4_nobodyLeftOnStoppedFeed` |
| `skip_post_register_check` | `s4_nobodyLeftOnStoppedFeed` |
| `replay_before_register` | `s1_noSilentGap` |
| `reset_per_attempt` | `s5_resetsFollowRestarts` |
| `reset_before_bump` | `s3_epochsMatch` |
| `broadcast_before_append` | `s6_liveInOrder` |

- [ ] **Step 1: Add the seven instance modules.** `npm run typecheck`. Expected: PASS.
- [ ] **Step 2: Run each row**

Run: `npx quint verify wal_feed.qnt --main=wal_feed_mut_<name> --invariant=<property> --backend=tlc`
Expected: a counterexample for every row. A row that passes means the property does not guard that design step: strengthen the property (and re-run Task 6, Step 5 for it) or, if the design step turns out to be unnecessary, record that as a finding.

- [ ] **Step 3: Record the table** (mutation, property, violated yes/no, trace length) in the README.
- [ ] **Step 4: Commit**

```bash
git add formal/wal_feed.qnt formal/README.md
git commit -m "test(formal): each safety property fails when its design step is removed"
```

---

### Task 8: Liveness

**Files:**
- Modify: `formal/wal_feed.qnt`, `formal/package.json` (script `verify:liveness`), `formal/README.md`

**Interfaces:**
- Consumes: the liveness route recorded by Task 1 (`tlc-backend`, `tla-export` or `none`).
- Produces: `noDeadlockBeforeQuiescence`, temporal properties `l1_stoppedFeedEndsStreams`, `l2_eventsDeliveredOrReset`, and a fairness condition `fairness`.

- If the route is `none`: write the two properties in the model anyway, mark them "not checked" in the Results table with the reason, and skip Steps 2 to 4.
- `noDeadlockBeforeQuiescence` (an invariant): if no action is enabled, then every bound is exhausted (`MAX_TXS` commits made, mailboxes empty, no subscriber mid-resume).
- `fairness`: weak fairness of every Consumer, Buffer, Subscriber and Watcher action. No fairness on `dbCommit`, `dbFailover`, `conDisconnect`, `conCrash`, `bufCrash`, `supGiveUp`, `subServerClose`, `cliDisconnect`, `cliBootstrap`: the environment may always decline to act.
- `l1_…`: under `fairness`, always (`feedStopped` implies eventually every subscriber that holds a registry entry reaches `"idle"`).
- `l2_…`: under `fairness`, for every subscriber that stays `"live"` forever while the Consumer stays `"streaming"` forever: every event owed to its client is eventually in `received`, or the client eventually has `needsBootstrap`.

- [ ] **Step 1: Write the invariant and check it** with `quint verify … --invariant=noDeadlockBeforeQuiescence --backend=tlc` on `wal_feed_small_repaired`. Expected: PASS.
- [ ] **Step 2: Write `fairness`, `l1`, `l2`. Check each first without fairness.** Expected: FAIL with a stuttering trace (the property is not trivially true).
- [ ] **Step 3: Check each under fairness** by the recorded route, on `wal_feed_tiny` first, then `wal_feed_small_repaired`. Expected: PASS, or a counterexample to triage as in Task 6, Step 4. Liveness checking is slower; if `wal_feed_small_repaired` passes 30 minutes, report `wal_feed_tiny` only and say so.
- [ ] **Step 4: Record results** in the README.
- [ ] **Step 5: Commit**

```bash
git add formal/wal_feed.qnt formal/package.json formal/README.md
git commit -m "feat(formal): liveness of the WAL feed under weak fairness"
```

---

### Task 9: README and the findings report

**Files:**
- Modify: `formal/README.md`

**Interfaces:**
- Consumes: every result recorded in Tasks 1, 6, 7, 8.

- [ ] **Step 1: Complete the README** with these sections, in this order: Purpose (three sentences, including that a model check says nothing about whether the Elixir matches the model); Install and run (the mise and npm commands, each npm script); Action-to-code map (one row per action: action, file, function); What the model leaves out (copy the spec's non-goals and each simplification made while building); Bounds checked; Results; Mutation checks; Findings; Model corrections; Assumed repairs.

- [ ] **Step 2: Verify the README's commands from a clean state**

Run: `rm -rf formal/node_modules && (cd formal && npm ci && npm run typecheck && npm test)`
Expected: PASS, 23 tests.

- [ ] **Step 3: Verify nothing outside the allowed paths changed**

Run: `git diff --stat main...HEAD`
Expected: only `formal/`, `mise.toml`, `.gitignore`, `docs/superpowers/`.

- [ ] **Step 4: Commit**

```bash
git add formal/README.md
git commit -m "docs(formal): how to run the WAL feed model, what it covers, and what it found"
```

- [ ] **Step 5: Report to the maintainer.** For each finding: the property, the shortest trace in code terms, how narrow the window is, whether the code has a seam for an ExUnit reproduction, and the assumed repair used. Ask whether to file issues. Do not file any before they answer.
