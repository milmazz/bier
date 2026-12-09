// A model of bier's WAL change feed: PostgreSQL, Bier.Wal.Consumer,
// Bier.Wal.Buffer, the SSE subscribers of Bier.Events, Bier.Wal.Watcher and
// contract-following clients. See formal/README.md for the action-to-code
// map, what the model leaves out, and the results.
//
// Granularity rule (from the design spec): one model step is one thing
// another process could observe or interleave with.
module wal_feed {
  // ---------------------------------------------------------------------
  // Constants
  // ---------------------------------------------------------------------
  const TABLES: Set[str]          // published tables
  const SUBS: Set[str]            // subscriber slots, one client each
  const MAX_TXS: int              // commits the Database may make
  const MAX_TX_EVENTS: int        // events per transaction, each on a table
  const RING_LIMIT: int           // events_buffer_size
  const MAX_RESTARTS: int         // consumer disconnects + crashes
  const MAX_BUFFER_CRASHES: int
  const MAX_RECONNECTS: int       // per client
  const EPOCHS: Set[int]          // database epochs (system id + timeline)
  const MUTATION: str             // "none" or one design break (README, "Mutation checks")
  const REPAIRS: Set[str]         // assumed repairs (README, "Assumed repairs")

  // ---------------------------------------------------------------------
  // Types
  // ---------------------------------------------------------------------
  // Bier.Wal.Cursor.t(): {{hi, lo}, seq}; the LSN is one integer here.
  type Cursor = { lsn: int, seq: int }
  // `epoch` is the epoch of the stream that produced the event (0 = nil).
  // `txIdx` is a ghost: the transaction's index in db.log, never read by
  // the modelled code, only by properties.
  type Event = { cursor: Cursor, table: str, epoch: int, txIdx: int }
  type Tx = { lsn: int, events: List[Event], oversized: bool }
  // Bier.Wal.Buffer's per-table `oldest` (nil | :wrapped | cursor), and its
  // `floor` (:unanchored is NoRecord).
  type Oldest = NoRecord | Wrapped | At(Cursor)
  type PlanResult = PlanOk | PlanReset(str)

  type Db = { log: List[Tx], epoch: int, lsn: int }
  // `ring` is what readers (the ETS traversal) see; `inserting` holds the
  // entries of an append that the Buffer is still writing, one ETS insert
  // per model step.
  type Buffer = {
    alive: bool,
    generation: int,
    epoch: int,
    floor: Oldest,
    ring: Set[Event],
    oldest: str -> Oldest,
    inserting: List[Event],
    crashes: int,
  }

  // ---------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------
  var db: Db
  var buffer: Buffer

  type State = { db: Db, buffer: Buffer }

  val S: State = { db: db, buffer: buffer }

  action goto(n: State): bool = all {
    db' = n.db,
    buffer' = n.buffer,
  }

  // ---------------------------------------------------------------------
  // Pure helpers
  // ---------------------------------------------------------------------
  pure val NO_EVENT: Event = { cursor: { lsn: -1, seq: -1 }, table: "", epoch: -1, txIdx: -1 }

  // Bier.Wal.Cursor.compare/2 == :lt
  pure def cursorLt(a: Cursor, b: Cursor): bool =
    a.lsn < b.lsn or (a.lsn == b.lsn and a.seq < b.seq)

  // Commit order, for properties only (txIdx is a ghost).
  pure def logLt(a: Event, b: Event): bool =
    a.txIdx < b.txIdx or (a.txIdx == b.txIdx and a.cursor.seq < b.cursor.seq)

  pure def minEvent(es: Set[Event]): Event =
    es.fold(NO_EVENT, (m, e) => if (m == NO_EVENT or cursorLt(e.cursor, m.cursor)) e else m)

  // Sorted by cursor (Enum.sort_by(fn {c, _t, _e} -> c end)).
  pure def sortEvents(es: Set[Event]): List[Event] =
    es.fold(List(), (l, e) =>
      l.select(x => cursorLt(x.cursor, e.cursor))
        .append(e)
        .concat(l.select(x => not(cursorLt(x.cursor, e.cursor)))))

  pure def listToSet(l: List[Event]): Set[Event] =
    l.foldl(Set(), (s, e) => s.union(Set(e)))

  // Every transaction shape: a non-empty list of up to MAX_TX_EVENTS tables.
  pure val TX_SHAPES: Set[List[str]] =
    1.to(MAX_TX_EVENTS)
      .fold(Set(List()), (acc, _i) => acc.union(acc.map(l => TABLES.map(t => l.append(t))).flatten()))
      .filter(l => l.length() >= 1)

  // An oversized transaction's events are never delivered; only the set of
  // tables it touched matters, so one event per table.
  pure val OVERSIZED_SHAPES: Set[List[str]] =
    TX_SHAPES.filter(l => l.indices().forall(i => l.indices().forall(j => i < j implies l[i] != l[j])))

  pure def freshOldest(tables: Set[str]): str -> Oldest = tables.mapBy(_t => NoRecord)

  // ---------------------------------------------------------------------
  // Bier.Wal.Buffer, as pure functions over its state
  // ---------------------------------------------------------------------

  // Buffer.handle_call({:new_generation, epoch}, ...)
  pure def newGeneration(b: Buffer, epoch: int): Buffer =
    { ...b, ring: Set(), generation: b.generation + 1, epoch: epoch, floor: NoRecord, oldest: freshOldest(b.oldest.keys()) }

  // One ETS insert of Buffer.handle_call({:append, entries}, ...)'s reduce:
  // insert, anchor the floor, restore_oldest/3, then evict/2.
  pure def insertOne(b: Buffer, e: Event): Buffer = {
    val ring1 = b.ring.union(Set(e))
    val floor1 = match b.floor { | NoRecord => At(e.cursor) | _ => b.floor }
    val oldest1 = match b.oldest.get(e.table) { | Wrapped => b.oldest.set(e.table, At(e.cursor)) | _ => b.oldest }
    val tableEvents = ring1.filter(x => x.table == e.table)
    if (tableEvents.size() > RING_LIMIT) {
      val victim = minEvent(tableEvents)
      val rest = tableEvents.exclude(Set(victim))
      val newOldest = if (rest.size() == 0) Wrapped else At(minEvent(rest).cursor)
      { ...b, ring: ring1.exclude(Set(victim)), floor: floor1, oldest: oldest1.set(e.table, newOldest) }
    } else {
      { ...b, ring: ring1, floor: floor1, oldest: oldest1 }
    }
  }

  pure def insertAll(b: Buffer, es: List[Event]): Buffer = es.foldl(b, (acc, e) => insertOne(acc, e))

  // Buffer.handle_call({:drop, tables}, ...) / forget_table/2
  pure def forget(b: Buffer, tables: Set[str]): Buffer =
    { ...b,
      ring: b.ring.filter(e => not(tables.contains(e.table))),
      oldest: b.oldest.keys().mapBy(t => if (tables.contains(t)) Wrapped else b.oldest.get(t)) }

  // before_floor?/2
  pure def beforeFloor(b: Buffer, c: Cursor): bool =
    match b.floor { | At(f) => cursorLt(c, f) | _ => true }

  // stale?/3
  pure def stale(b: Buffer, t: str, c: Cursor): bool =
    match b.oldest.get(t) { | NoRecord => false | Wrapped => true | At(o) => cursorLt(c, o) }

  // Buffer.handle_call({:replay_plan, tables, {cursor, epoch}, generation}, ...)
  // An epoch of 0 stands for nil (unknown) on either side.
  pure def replayPlan(b: Buffer, tables: Set[str], c: Cursor, epoch: int, generation: int): PlanResult =
    if (generation != b.generation or (epoch != 0 and b.epoch != 0 and epoch != b.epoch) or beforeFloor(b, c))
      PlanReset("stream_restarted")
    else if (tables.exists(t => stale(b, t, c)))
      PlanReset("history_evicted")
    else
      PlanOk

  // collect_after/4 for one table, read from the ETS table (the subscriber's
  // process, concurrently with the Buffer's writes). A set; the caller sorts.
  pure def entriesAfter(b: Buffer, t: str, c: Cursor): Set[Event] =
    b.ring.filter(e => e.table == t and cursorLt(c, e.cursor))

  pure def bufferBusy(b: Buffer): bool = b.inserting.length() > 0

  // A GenServer.call to the Buffer is served only when it is alive and not
  // inside another handle_call (an append still inserting).
  pure def bufferServes(b: Buffer): bool = b.alive and not(bufferBusy(b))

  // ---------------------------------------------------------------------
  // Init
  // ---------------------------------------------------------------------
  pure def initialEpoch: int = EPOCHS.fold(-1, (m, e) => if (m == -1 or e < m) e else m)

  pure val INIT_BUFFER: Buffer = {
    alive: true, generation: 0, epoch: 0, floor: NoRecord, ring: Set(),
    oldest: freshOldest(TABLES), inserting: List(), crashes: 0,
  }

  action init = all {
    db' = { log: List(), epoch: initialEpoch, lsn: 1 },
    buffer' = INIT_BUFFER,
  }

  // ---------------------------------------------------------------------
  // Database (PostgreSQL)
  // ---------------------------------------------------------------------

  // A committed transaction: one event per entry of `shape`, cursors
  // {lsn, 0..n-1} (Consumer.deliver/4's Enum.with_index).
  pure def mkTx(d: Db, shape: List[str], oversized: bool): Tx = {
    lsn: d.lsn,
    oversized: oversized,
    events: shape.foldl(List(), (acc, t) =>
      acc.append({ cursor: { lsn: d.lsn, seq: acc.length() }, table: t, epoch: d.epoch, txIdx: d.log.length() })),
  }

  pure def commitP(st: State, shape: List[str], oversized: bool): State =
    { ...st, db: { ...st.db, log: st.db.log.append(mkTx(st.db, shape, oversized)), lsn: st.db.lsn + 1 } }

  action dbCommitOf(shape: List[str], oversized: bool): bool = all {
    db.log.length() < MAX_TXS,
    goto(commitP(S, shape, oversized)),
  }

  action dbCommit = any {
    nondet shape = TX_SHAPES.oneOf()
    dbCommitOf(shape, false),
    nondet shape = OVERSIZED_SHAPES.oneOf()
    dbCommitOf(shape, true),
  }

  // A failover to a standby, or a cutover to another cluster: a new epoch,
  // and LSNs may go back (a standby that was behind reissues positions).
  action dbFailoverOf(epoch: int, lsnBack: bool): bool = all {
    epoch > db.epoch,
    goto({ ...S, db: { ...db, epoch: epoch, lsn: if (lsnBack and db.lsn > 1) db.lsn - 1 else db.lsn } }),
  }

  action dbFailover = {
    nondet epoch = EPOCHS.oneOf()
    nondet lsnBack = Set(true, false).oneOf()
    dbFailoverOf(epoch, lsnBack)
  }

  // ---------------------------------------------------------------------
  // Buffer actions
  // ---------------------------------------------------------------------

  // Bier.Wal.Buffer.new_generation/2 (served by handle_call)
  action bufNewGeneration(epoch: int): bool = all {
    bufferServes(buffer),
    goto({ ...S, buffer: newGeneration(buffer, epoch) }),
  }

  // Bier.Wal.Buffer.append/2 accepted by handle_call: the entries become
  // visible one ETS insert at a time (bufInsertNext), unless the
  // "atomic_append" repair is assumed, in which case all at once.
  pure def appendStartP(b: Buffer, events: List[Event]): Buffer =
    if (REPAIRS.contains("atomic_append")) insertAll(b, events)
    else { ...b, inserting: events }

  action bufAppendStart(events: List[Event]): bool = all {
    bufferServes(buffer),
    events.length() > 0,
    goto({ ...S, buffer: appendStartP(buffer, events) }),
  }

  // One :ets.insert (plus its evict/2) inside handle_call({:append, ...}).
  pure def insertNextP(st: State): State =
    { ...st, buffer: { ...insertOne(st.buffer, st.buffer.inserting.head()), inserting: st.buffer.inserting.tail() } }

  action bufInsertNext = all {
    buffer.alive,
    bufferBusy(buffer),
    goto(insertNextP(S)),
  }

  // Bier.Wal.Buffer.drop/2
  action bufDrop(tables: Set[str]): bool = all {
    bufferServes(buffer),
    goto({ ...S, buffer: forget(buffer, tables) }),
  }

  // The Buffer process dies; its ETS tables go with it.
  pure def bufCrashP(st: State): State =
    { ...st, buffer: { ...st.buffer, alive: false, ring: Set(), inserting: List(), crashes: st.buffer.crashes + 1 } }

  action bufCrash = all {
    buffer.alive,
    buffer.crashes < MAX_BUFFER_CRASHES,
    goto(bufCrashP(S)),
  }

  // Bier.Wal.Supervisor restarts the Buffer (Buffer.init/1: generation 0,
  // epoch nil, floor :unanchored).
  pure def bufRestartP(st: State): State =
    { ...st, buffer: { ...INIT_BUFFER, crashes: st.buffer.crashes } }

  action bufRestart = all {
    not(buffer.alive),
    goto(bufRestartP(S)),
  }

  // ---------------------------------------------------------------------
  // Step
  // ---------------------------------------------------------------------
  action step = any {
    dbCommit,
    dbFailover,
    bufNewGeneration(db.epoch),
    // Scaffolding until the Consumer exists: append the latest commit, as
    // long as it is past everything retained (as within one generation).
    all {
      db.log.length() > 0,
      buffer.ring.forall(e => cursorLt(e.cursor, db.log[db.log.length() - 1].events[0].cursor)),
      bufAppendStart(db.log[db.log.length() - 1].events),
    },
    bufInsertNext,
    nondet tables = TABLES.powerset().exclude(Set(Set())).oneOf()
    bufDrop(tables),
    bufCrash,
    bufRestart,
  }

  // ---------------------------------------------------------------------
  // Invariants
  // ---------------------------------------------------------------------
  val ringWithinLimit: bool =
    TABLES.forall(t => buffer.ring.filter(e => e.table == t).size() <= RING_LIMIT)

  // Every At(c) names the lowest cursor of its table in the ring, and a
  // Wrapped table retains nothing. (A dead Buffer has no state to judge.)
  val oldestConsistent: bool =
    buffer.alive implies TABLES.forall(t => {
      val es = buffer.ring.filter(e => e.table == t)
      match buffer.oldest.get(t) {
        | NoRecord => true
        | Wrapped => es.size() == 0
        | At(c) => es.size() > 0 and minEvent(es).cursor == c
      }
    })
}

module wal_feed_tiny {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 2,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 1,
    MAX_RESTARTS = 1,
    MAX_BUFFER_CRASHES = 1,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1),
    MUTATION = "none",
    REPAIRS = Set()
  ).*
}

module wal_feed_small {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1", "s2"),
    MAX_TXS = 3,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 2,
    MAX_RESTARTS = 2,
    MAX_BUFFER_CRASHES = 1,
    MAX_RECONNECTS = 2,
    EPOCHS = Set(1, 2),
    MUTATION = "none",
    REPAIRS = Set()
  ).*
}
