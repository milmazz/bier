// Scenario tests: each pins one behaviour of the model to the Elixir it
// stands for. Run with `npm test`.
module wal_feed_test {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 3,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 2,
    MAX_RESTARTS = 2,
    MAX_BUFFER_CRASHES = 1,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1, 2),
    MUTATION = "none",
    REPAIRS = Set(),
    ENV = Set("oversized", "dup_tables", "ddl", "slot_failure", "server_close", "give_up")
  ).* from "./wal_feed"

  // --- Task 2: Database and Buffer -------------------------------------

  // Three single-event transactions on "A" with RING_LIMIT=2: the ring
  // keeps the last two, and oldest("A") names the second (Buffer.evict/2).
  run appendThenEvictTest =
    init
      .then(dbCommitOf(["A"], false))
      .then(bufAppendStart(db.log[0].events))
      .then(bufInsertNext)
      .then(dbCommitOf(["A"], false))
      .then(bufAppendStart(db.log[1].events))
      .then(bufInsertNext)
      .expect(buffer.oldest.get("A") == NoRecord)
      .then(dbCommitOf(["A"], false))
      .then(bufAppendStart(db.log[2].events))
      .then(bufInsertNext)
      .expect(and {
        buffer.ring == Set(db.log[1].events[0], db.log[2].events[0]),
        buffer.oldest.get("A") == At(db.log[1].events[0].cursor),
      })

  // The floor is :unanchored after a bump, and anchored by the first insert.
  run floorAnchorsOnFirstAppendTest =
    init
      .then(bufNewGeneration(1))
      .expect(buffer.floor == NoRecord)
      .then(dbCommitOf(["A"], false))
      .then(bufAppendStart(db.log[0].events))
      .then(bufInsertNext)
      .expect(buffer.floor == At(db.log[0].events[0].cursor))

  // A cursor below the floor resets with "stream_restarted".
  run planResetsBelowFloorTest =
    init
      .then(bufNewGeneration(1))
      .then(dbCommitOf(["A"], false))
      .then(dbCommitOf(["A"], false))
      .then(bufAppendStart(db.log[1].events))
      .then(bufInsertNext)
      .expect(replayPlan(buffer, Set("A"), { lsn: 0, seq: 0 }, 1, 1) == PlanReset("stream_restarted"))

  // After Buffer.drop/2, a cursor into that table resets "history_evicted".
  run planResetsWhenWrappedTest =
    init
      .then(bufNewGeneration(1))
      .then(dbCommitOf(["A"], false))
      .then(bufAppendStart(db.log[0].events))
      .then(bufInsertNext)
      .then(bufDrop(Set("A")))
      .expect(replayPlan(buffer, Set("A"), db.log[0].events[0].cursor, 1, 1) == PlanReset("history_evicted"))

  // A cursor from another epoch resets "stream_restarted", whatever its position.
  run planResetsOtherEpochTest =
    init
      .then(bufNewGeneration(2))
      .then(dbCommitOf(["A"], false))
      .then(bufAppendStart(db.log[0].events))
      .then(bufInsertNext)
      .expect(replayPlan(buffer, Set("A"), db.log[0].events[0].cursor, 1, 1) == PlanReset("stream_restarted"))

  // A transaction with event 0 on "A" and event 1 on "B": after one insert,
  // readers see event 0 only and one insert is still to come.
  run tornInsertVisibleTest =
    init
      .then(dbCommitOf(["A", "B"], false))
      .then(bufAppendStart(db.log[0].events))
      .then(bufInsertNext)
      .expect(and {
        buffer.ring == Set(db.log[0].events[0]),
        buffer.inserting.length() == 1,
      })

  // --- Task 3: Consumer ------------------------------------------------

  // A failing CREATE_REPLICATION_SLOT is retried with no bump and no reset.
  run slotFailureAnnouncesNothingTest =
    init
      .then(conConnect)
      .then(conSlotFail)
      .then(conSlotFail)
      .expect(and { ghost.bumps == 0, ghost.resets == 0, buffer.generation == 0 })

  // A successful slot bumps the Buffer's generation, then announces once.
  run restartBumpsThenAnnouncesTest =
    init
      .then(conConnect)
      .then(conSlotOk)
      .expect(and { buffer.generation == 1, ghost.resets == 0 })
      .then(conAnnounceRestart)
      .expect(and { buffer.generation == 1, ghost.resets == 1, consumer.phase == "streaming" })

  // A temporary slot starts at the current LSN: commits made while no slot
  // streams are never delivered.
  run commitsWhileDownAreSkippedTest =
    init
      .then(dbCommitOf(["A"], false))
      .then(conConnect)
      .then(conSlotOk)
      .then(conAnnounceRestart)
      .expect(and { consumer.next == 1, buffer.ring == Set() })
      .then(conTakeTx.fail())

  // An oversized transaction drops its tables' history and queues only
  // transaction_too_large resets.
  run oversizedTxDropsAndResetsTest =
    init
      .then(conConnect)
      .then(conSlotOk)
      .then(conAnnounceRestart)
      .then(dbCommitOf(["A", "B"], true))
      .then(conTakeTx)
      .expect(and {
        buffer.oldest.get("A") == Wrapped,
        buffer.oldest.get("B") == Wrapped,
        consumer.pending == [{ table: "A", msg: Reset("transaction_too_large") }, { table: "B", msg: Reset("transaction_too_large") }],
      })

  // The consumer can die between the bump and its announcement.
  run crashBetweenBumpAndAnnounceTest =
    init
      .then(conConnect)
      .then(conSlotOk)
      .then(conCrash)
      .expect(and { ghost.bumps == 1, ghost.resets == 0, consumer.phase == "disconnected" })

  // --- Task 4: Subscriber and Client -----------------------------------

  // The consumer connects, creates its slot, bumps and announces.
  run consumerUp =
    conConnect.then(conSlotOk).then(conAnnounceRestart)

  // The consumer streams the next commit of one event: append, broadcast.
  run stream1 =
    conTakeTx.then(bufInsertNext).then(conBroadcastNext)

  // A fresh stream on `tables` with no Last-Event-ID, up to loop/6.
  run liveOn(tables: Set[str]): bool =
    subConnectOf("s1", tables)
      .then(subRegister("s1"))
      .then(subReadEpoch("s1"))
      .then(subCheckFlag("s1"))

  // A resuming stream, up to the first plan call.
  run resumeOn(tables: Set[str]): bool =
    subConnectOf("s1", tables)
      .then(subRegister("s1"))
      .then(subReadEpoch("s1"))
      .then(subCheckFlag("s1"))
      .then(subReadGeneration("s1"))
      .then(subPlan("s1"))

  run reconnect =
    cliDisconnect("s1")

  pure def ev(f: Frame): Event = match f { | EventFrame(x) => x.event | _ => NO_EVENT }

  // Live frames arrive in commit order.
  run liveDeliveryInOrderTest =
    init
      .then(consumerUp)
      .then(liveOn(Set("A")))
      .then(cliBootstrap("s1"))
      .expect(subs.get("s1").pc == "live")
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subReceive("s1"))
      .expect(ev(clients.get("s1").lastFrame) == db.log[0].events[0])
      .then(subReceive("s1"))
      .expect(and {
        ev(clients.get("s1").lastFrame) == db.log[1].events[0],
        clients.get("s1").received == Set(db.log[0].events[0], db.log[1].events[0]),
        not(ghost.s6Bad),
        not(ghost.s3Bad),
      })

  // A resume replays everything after its cursor, sorted.
  run resumeReplaysAfterCursorTest =
    init
      .then(consumerUp)
      .then(liveOn(Set("A", "B")))
      .then(cliBootstrap("s1"))
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subReceive("s1"))
      .then(reconnect)
      .then(dbCommitOf(["B"], false))
      .then(stream1)
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(resumeOn(Set("A", "B")))
      .then(subTraverseNext("s1"))
      .then(subTraverseNext("s1"))
      .then(subReplan("s1"))
      .expect(subs.get("s1").replayed == [db.log[1].events[0], db.log[2].events[0]])

  // A cursor from before a consumer restart resets stream_restarted.
  run resumeBelowFloorResetsTest =
    init
      .then(consumerUp)
      .then(liveOn(Set("A")))
      .then(cliBootstrap("s1"))
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subReceive("s1"))
      .then(reconnect)
      .then(conDisconnect)
      .then(consumerUp)
      .then(resumeOn(Set("A")))
      .expect(and {
        clients.get("s1").lastFrame == ResetFrame("stream_restarted"),
        clients.get("s1").needsBootstrap,
        subs.get("s1").pc == "live",
      })

  // An eviction between the two plan calls turns the replay into a reset.
  run evictionDuringReplayResetsTest =
    init
      .then(consumerUp)
      .then(liveOn(Set("A")))
      .then(cliBootstrap("s1"))
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subReceive("s1"))
      .then(reconnect)
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(resumeOn(Set("A")))
      .expect(subs.get("s1").pc == "traversing")
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subTraverseNext("s1"))
      .then(subReplan("s1"))
      .expect(and {
        clients.get("s1").lastFrame == ResetFrame("history_evicted"),
        clients.get("s1").received == Set(),
      })

  // An event appended and broadcast between registration and the plan is
  // replayed and then delivered live again: a duplicate, not a gap.
  run duplicateWindowTest =
    init
      .then(consumerUp)
      .then(liveOn(Set("A")))
      .then(cliBootstrap("s1"))
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subReceive("s1"))
      .then(reconnect)
      .then(subConnectOf("s1", Set("A")))
      .then(subRegister("s1"))
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subReadEpoch("s1"))
      .then(subCheckFlag("s1"))
      .then(subReadGeneration("s1"))
      .then(subPlan("s1"))
      .then(subTraverseNext("s1"))
      .then(subReplan("s1"))
      .then(subWriteReplayNext("s1"))
      .expect(ev(clients.get("s1").lastFrame) == db.log[1].events[0])
      .then(subWriteReplayNext("s1"))
      .then(subReceive("s1"))
      .expect(and {
        ev(clients.get("s1").lastFrame) == db.log[1].events[0],
        clients.get("s1").received == Set(db.log[0].events[0], db.log[1].events[0]),
      })

  // The suspect: a subscriber on two tables resumes while a transaction
  // with event 0 on the first-traversed table and event 1 on the other is
  // being inserted. The traversal reads the first table before event 0
  // lands and the second after event 1 does: the replay holds event 1 only,
  // and the second plan call sees nothing wrong.
  run suspectTornReplayTest =
    init
      .then(consumerUp)
      .then(liveOn(Set("A", "B")))
      .then(cliBootstrap("s1"))
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subReceive("s1"))
      .then(reconnect)
      .then(dbCommitOf([TABLE_ORDER[0], TABLE_ORDER[1]], false))
      .then(resumeOn(Set("A", "B")))
      .then(subTraverseNext("s1"))
      .then(conTakeTx)
      .then(bufInsertNext)
      .then(bufInsertNext)
      .then(subTraverseNext("s1"))
      .then(subReplan("s1"))
      .expect(subs.get("s1").replayed == [db.log[1].events[1]])

  // The same tear across two transactions, each of one event: the
  // traversal reads the first table before transaction 1 lands and the
  // second after transaction 2 does. Making one transaction's inserts
  // atomic would not prevent this.
  run crossTxTornReplayTest =
    init
      .then(consumerUp)
      .then(liveOn(Set("A", "B")))
      .then(cliBootstrap("s1"))
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subReceive("s1"))
      .then(reconnect)
      .then(resumeOn(Set("A", "B")))
      .then(subTraverseNext("s1"))
      .then(dbCommitOf([TABLE_ORDER[0]], false))
      .then(stream1)
      .then(dbCommitOf([TABLE_ORDER[1]], false))
      .then(stream1)
      .then(subTraverseNext("s1"))
      .then(subReplan("s1"))
      .expect(subs.get("s1").replayed == [db.log[2].events[0]])
      .then(subWriteReplayNext("s1"))
      .expect(not(s1_noSilentGap))

  // The client's first read can come before the subscription exists: an
  // event committed and delivered in between reaches nobody.
  run bootstrapBeforeRegisterTest =
    init
      .then(consumerUp)
      .then(subConnectOf("s1", Set("A")))
      .then(cliBootstrap("s1"))
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subRegister("s1"))
      .expect(and {
        clients.get("s1").bootstrapAt == 0,
        subs.get("s1").mailbox == [],
        clients.get("s1").received == Set(),
      })

  // release/1 unregisters and drops the mailbox; the next stream starts
  // with nothing and is not registered until it registers.
  run reconnectStartsWithEmptyMailboxTest =
    init
      .then(consumerUp)
      .then(liveOn(Set("A")))
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .expect(subs.get("s1").mailbox.length() == 1)
      .then(reconnect)
      .then(subConnectOf("s1", Set("A")))
      .expect(and { subs.get("s1").mailbox == [], registry == Set() })
      .then(subRegister("s1"))
      .expect(registry == Set({ sub: "s1", table: "A" }))

  // The Buffer dying between the plan and the traversal is a reset.
  run bufferCrashDuringReplayResetsTest =
    init
      .then(consumerUp)
      .then(liveOn(Set("A")))
      .then(cliBootstrap("s1"))
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subReceive("s1"))
      .then(reconnect)
      .then(resumeOn(Set("A")))
      .then(bufCrash)
      .then(subTraverseNext("s1"))
      .expect(clients.get("s1").lastFrame == ResetFrame("stream_restarted"))

  // --- Task 5: Watcher and the give-up ---------------------------------

  run watcherDone =
    watSetFlag.then(watSnapshotSubscribers).then(watTellNext).then(watTellNext)

  // A live subscriber is told and closes with bier:closed feed_stopped.
  run giveUpClosesLiveSubscriberTest =
    init
      .then(consumerUp)
      .then(liveOn(Set("A")))
      .then(supGiveUp)
      .then(watcherDone)
      .expect(watcher.phase == "done")
      .then(subReceive("s1"))
      .expect(and {
        clients.get("s1").lastFrame == ClosedFrame("feed_stopped"),
        subs.get("s1").pc == "idle",
        registry == Set(),
      })

  // A stream that passed feed_available/2 but registers after the Watcher
  // looked: it is not told, and sees the flag instead.
  run registerAfterSnapshotSeesFlagTest =
    init
      .then(consumerUp)
      .then(subConnectOf("s1", Set("A")))
      .then(supGiveUp)
      .then(watSetFlag)
      .then(watSnapshotSubscribers)
      .expect(watcher.toTell == Set())
      .then(subRegister("s1"))
      .then(subReadEpoch("s1"))
      .then(subCheckFlag("s1"))
      .expect(clients.get("s1").lastFrame == ClosedFrame("feed_stopped"))

  // A resume racing the give-up finds no Buffer and resets; it never
  // traverses anything.
  run resumeAfterGiveUpNeverTraversesTest =
    init
      .then(consumerUp)
      .then(liveOn(Set("A")))
      .then(cliBootstrap("s1"))
      .then(dbCommitOf(["A"], false))
      .then(stream1)
      .then(subReceive("s1"))
      .then(reconnect)
      .then(subConnectOf("s1", Set("A")))
      .then(supGiveUp)
      .then(subRegister("s1"))
      .then(subReadEpoch("s1"))
      .then(subCheckFlag("s1"))
      .then(subReadGeneration("s1"))
      .expect(and {
        clients.get("s1").lastFrame == ResetFrame("stream_restarted"),
        clients.get("s1").received == Set(),
      })
      .then(watcherDone)
      .then(subReceive("s1"))
      .expect(and {
        clients.get("s1").lastFrame == ClosedFrame("feed_stopped"),
        clients.get("s1").received == Set(),
      })
}
