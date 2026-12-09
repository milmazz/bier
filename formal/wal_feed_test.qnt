// Scenario tests: each pins one behaviour of the model to the Elixir it
// stands for. Run with `npm test`.
module wal_feed_test {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 3,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 1,
    MAX_RESTARTS = 2,
    MAX_BUFFER_CRASHES = 1,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1, 2),
    MUTATION = "none",
    REPAIRS = Set()
  ).* from "./wal_feed"

  // --- Task 2: Database and Buffer -------------------------------------

  // Two single-event transactions on "A" with RING_LIMIT=1: the ring keeps
  // only the second, and oldest("A") names it (Buffer.evict/2).
  run appendThenEvictTest =
    init
      .then(dbCommitOf(["A"], false))
      .then(bufAppendStart(db.log[0].events))
      .then(bufInsertNext)
      .then(dbCommitOf(["A"], false))
      .then(bufAppendStart(db.log[1].events))
      .then(bufInsertNext)
      .expect(and {
        buffer.ring == Set(db.log[1].events[0]),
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
      .then(conIdentify)
      .then(conSlotFail)
      .then(conSlotFail)
      .expect(and { ghost.bumps == 0, ghost.resets == 0, buffer.generation == 0 })

  // A successful slot bumps the Buffer's generation, then announces once.
  run restartBumpsThenAnnouncesTest =
    init
      .then(conConnect)
      .then(conIdentify)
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
      .then(conIdentify)
      .then(conSlotOk)
      .then(conAnnounceRestart)
      .expect(and { consumer.next == 1, buffer.ring == Set() })
      .then(conTakeTx.fail())

  // An oversized transaction drops its tables' history and queues only
  // transaction_too_large resets.
  run oversizedTxDropsAndResetsTest =
    init
      .then(conConnect)
      .then(conIdentify)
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
      .then(conIdentify)
      .then(conSlotOk)
      .then(conCrash)
      .expect(and { ghost.bumps == 1, ghost.resets == 0, consumer.phase == "disconnected" })
}
