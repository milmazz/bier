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
  // Environment features a configuration switches on (README, "Bounds"):
  // "oversized" transactions, "dup_tables" (two events of one transaction
  // on the same table), "ddl" (a relation change inside an append),
  // "slot_failure", "server_close" (token expiry, revocation, overload),
  // "give_up" (the WAL supervisor's).
  const ENV: Set[str]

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

  // What a subscriber's mailbox can hold: {:bier_wal_event, ...},
  // {:bier_wal_reset, reason}, :bier_wal_feed_stopped.
  type Msg = WalEvent(Event) | Reset(str) | FeedStopped
  // One Events.broadcast_table/3 still to be made.
  type Bcast = { table: str, msg: Msg }

  // `phase`: "disconnected" | "creating_slot" | "bumped" | "streaming" |
  // "appending" | "broadcasting", plus "broadcasting_first" and
  // "append_late" under MUTATION "broadcast_before_append".
  type Consumer = {
    phase: str,
    epoch: int,            // from IDENTIFY_SYSTEM (handle_result/2, epoch/1)
    next: int,             // index into db.log of the next commit to stream
    pending: List[Bcast],  // the rest of deliver/4's broadcasts
    txEvents: List[Event], // the entries of the append in flight
    restarts: int,         // disconnects + crashes so far
    slotFailures: int,     // failed CREATE_REPLICATION_SLOT attempts so far
    gaveUp: bool,          // Bier.Wal.Supervisor gave up: never runs again
  }

  type Registration = { sub: str, table: str }

  type Resume = NoResume | ResumeFrom({ cursor: Cursor, epoch: int })

  // The stream half of Bier.Events, one per subscriber slot. `inc` counts
  // the slot's streams: a new stream is a new process (table responses
  // send `Connection: close`), so a message addressed to an older stream
  // never reaches a newer one.
  // `pc`: "idle" | "preamble_sent" | "registered" | "epoch_read" |
  // "flag_checked" | "generation_read" | "traversing" | "writing_replay" |
  // "registering" (MUTATION "replay_before_register" only) | "live".
  // A stream that ends is released in the same step and goes back to "idle".
  type Sub = {
    pc: str,
    inc: int,
    tables: Set[str],
    mailbox: List[Msg],
    epoch: int,            // sub.epoch: stamped into every id: (0 = nil)
    generation: int,       // Buffer.generation/1 as read before the plan
    resume: Resume,        // the Last-Event-ID the stream was opened with
    todo: List[str],       // tables the traversal has not read yet
    gathered: Set[Event],  // what the traversal has collected so far
    replayed: List[Event], // the sorted replay being written
    written: int,          // how many of `replayed` have been written
    planned: Set[Event],   // ghost: ring entries owed at the first plan (S2a)
    limit: Cursor,         // "snapshot_replay" repair only: newest entry at the first plan
    replayDone: bool,
  }

  // History variables, read only by properties and tests.
  type Ghost = {
    bumps: int,              // Buffer.new_generation calls
    resets: int,             // stream_restarted announcements
    announcedThisBump: bool,
    doubleAnnounce: bool,    // a bump announced twice (S5)
    failedEffects: int,      // bumps/announcements made by a failed slot attempt (S5)
    ddlDrops: int,           // relation changes (intern_relation's forget_table)
    s3Bad: bool,             // an id: was stamped with another epoch than its event's (S3)
    s6Bad: bool,             // a live frame was written out of commit order (S6)
  }

  // What the client has read off its stream.
  type Frame = NoFrame | EventFrame({ event: Event, stampedEpoch: int }) | ResetFrame(str) | ClosedFrame(str)

  // An SSE client following the documented contract (guide, "Resume and
  // reset"): it resumes with the id of the last frame it received, and on
  // any bier:reset drops that id and re-bootstraps with a plain GET.
  type Client = {
    tables: Set[str],      // its subscription, chosen on the first connect
    connected: bool,
    stopped: bool,         // told feed_stopped: never reconnects
    connects: int,
    bootstrapAt: int,      // length(db.log) at its last bootstrapping GET; -1 before the first
    needsBootstrap: bool,
    received: Set[Event],  // events received since its last reset
    lastFrame: Frame,
    lastId: Resume,        // Last-Event-ID it would send
    liveHigh: Event,       // ghost (S6): latest live event written on this connection
  }

  // Bier.Wal.Watcher. `phase`: "watching" | "flagged" | "announcing" |
  // "done", plus "told" under MUTATION "announce_before_flag". `toTell`
  // holds the subscriber processes (slot and stream number) it looked up.
  type Watcher = { phase: str, toTell: Set[{ sub: str, inc: int }] }

  // ---------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------
  var db: Db
  var buffer: Buffer
  var consumer: Consumer
  var registry: Set[Registration]
  var subs: str -> Sub
  var ghost: Ghost
  var feedStopped: bool    // Bier.Wal.feed_stopped?/1 (:persistent_term)
  var clients: str -> Client
  var walSup: { alive: bool }  // Bier.Wal.Supervisor (restart: :temporary)
  var watcher: Watcher

  type State = {
    db: Db,
    buffer: Buffer,
    consumer: Consumer,
    registry: Set[Registration],
    subs: str -> Sub,
    ghost: Ghost,
    feedStopped: bool,
    clients: str -> Client,
    walSup: { alive: bool },
    watcher: Watcher,
  }

  val S: State = {
    db: db,
    buffer: buffer,
    consumer: consumer,
    registry: registry,
    subs: subs,
    ghost: ghost,
    feedStopped: feedStopped,
    clients: clients,
    walSup: walSup,
    watcher: watcher,
  }

  action goto(n: State): bool = all {
    db' = n.db,
    buffer' = n.buffer,
    consumer' = n.consumer,
    registry' = n.registry,
    subs' = n.subs,
    ghost' = n.ghost,
    feedStopped' = n.feedStopped,
    clients' = n.clients,
    walSup' = n.walSup,
    watcher' = n.watcher,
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

  pure def maxCursor(es: Set[Event]): Cursor =
    es.fold({ lsn: -1, seq: -1 }, (m, e) => if (cursorLt(m, e.cursor)) e.cursor else m)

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

  pure val INIT_CONSUMER: Consumer = {
    phase: "disconnected", epoch: 0, next: 0, pending: List(), txEvents: List(),
    restarts: 0, slotFailures: 0, gaveUp: false,
  }

  pure val IDLE_SUB: Sub = {
    pc: "idle", inc: 0, tables: Set(), mailbox: List(), epoch: 0, generation: 0,
    resume: NoResume, todo: List(), gathered: Set(), replayed: List(), written: 0,
    planned: Set(), replayDone: false, limit: { lsn: -1, seq: -1 },
  }

  pure val INIT_GHOST: Ghost = {
    bumps: 0, resets: 0, announcedThisBump: false, doubleAnnounce: false,
    failedEffects: 0, ddlDrops: 0, s3Bad: false, s6Bad: false,
  }

  pure val INIT_CLIENT: Client = {
    tables: Set(), connected: false, stopped: false, connects: 0, bootstrapAt: -1,
    needsBootstrap: false, received: Set(), lastFrame: NoFrame, lastId: NoResume,
    liveHigh: NO_EVENT,
  }

  action init = all {
    db' = { log: List(), epoch: initialEpoch, lsn: 1 },
    buffer' = INIT_BUFFER,
    consumer' = INIT_CONSUMER,
    registry' = Set(),
    subs' = SUBS.mapBy(_s => IDLE_SUB),
    ghost' = INIT_GHOST,
    feedStopped' = false,
    clients' = SUBS.mapBy(_s => INIT_CLIENT),
    walSup' = { alive: true },
    watcher' = { phase: "watching", toTell: Set() },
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

  // Distinct tables within a transaction, unless ENV has "dup_tables".
  pure val COMMIT_SHAPES: Set[List[str]] =
    if (ENV.contains("dup_tables")) TX_SHAPES else OVERSIZED_SHAPES

  action dbCommit = any {
    nondet shape = COMMIT_SHAPES.oneOf()
    dbCommitOf(shape, false),
    all {
      ENV.contains("oversized"),
      nondet shape = OVERSIZED_SHAPES.oneOf()
      dbCommitOf(shape, true),
    },
  }

  // A failover to a standby, or a cutover to another cluster: a new epoch,
  // and LSNs may go back (a standby that was behind reissues positions).
  // Only between replication connections: the consumer's connection is to
  // the old server and does not survive it.
  action dbFailoverOf(epoch: int, lsnBack: bool): bool = all {
    epoch > db.epoch,
    consumer.phase == "disconnected",
    goto({ ...S, db: { ...db, epoch: epoch, lsn: if (lsnBack and db.lsn > 1) db.lsn - 1 else db.lsn } }),
  }

  action dbFailover = {
    nondet epoch = EPOCHS.oneOf()
    nondet lsnBack = Set(true, false).oneOf()
    dbFailoverOf(epoch, lsnBack)
  }

  // ---------------------------------------------------------------------
  // Registry (Bier.Events.Registry) sends
  // ---------------------------------------------------------------------

  pure def pushMsg(st: State, s: str, m: Msg): State =
    { ...st, subs: st.subs.set(s, { ...st.subs.get(s), mailbox: st.subs.get(s).mailbox.append(m) }) }

  // Events.broadcast_table/3: one lookup and the sends that follow it, as
  // one step. A new stream is a new process, so a send that looked up an
  // entry just before it was unregistered can only land in a mailbox that
  // is already being discarded; merging the two loses no behaviour.
  pure def sendToTable(st: State, t: str, m: Msg): State =
    st.subs.keys().fold(st, (acc, s) => if (st.registry.contains({ sub: s, table: t })) pushMsg(acc, s, m) else acc)

  // Events.table_subscribers/1 followed by a send to each.
  pure def sendToAllTableSubs(st: State, m: Msg): State =
    st.subs.keys().fold(st, (acc, s) => if (st.registry.exists(r => r.sub == s)) pushMsg(acc, s, m) else acc)

  // ---------------------------------------------------------------------
  // Buffer actions
  // ---------------------------------------------------------------------

  // Bier.Wal.Buffer.new_generation/2 (served by handle_call). Called by the
  // consumer (conSlotOk); a standalone action only for scenario tests.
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

  // Called by the consumer (conTakeTx); a standalone action only for tests.
  action bufAppendStart(events: List[Event]): bool = all {
    bufferServes(buffer),
    events.length() > 0,
    goto({ ...S, buffer: appendStartP(buffer, events) }),
  }

  // The last insert is handle_call's reply: the consumer's append/2 returns
  // and deliver/4 goes on to its broadcasts (merged: nothing can observe the
  // consumer between the two).
  pure def appendRepliedP(st: State): State =
    if (st.buffer.inserting.length() == 0 and st.consumer.phase == "appending")
      { ...st, consumer: { ...st.consumer, phase: if (st.consumer.pending.length() > 0) "broadcasting" else "streaming" } }
    else st

  // One :ets.insert (plus its evict/2) inside handle_call({:append, ...}).
  pure def insertNextP(st: State): State =
    appendRepliedP({ ...st, buffer: { ...insertOne(st.buffer, st.buffer.inserting.head()), inserting: st.buffer.inserting.tail() } })

  action bufInsertNext = all {
    buffer.alive,
    bufferBusy(buffer),
    goto(insertNextP(S)),
  }

  // The same insert when the entry's relation changed (a DDL):
  // intern_relation/3 forgets the table's history first (forget_table/2).
  // At most once per behaviour.
  action bufRelationChange = all {
    ENV.contains("ddl"),
    buffer.alive,
    bufferBusy(buffer),
    ghost.ddlDrops < 1,
    val st1 = { ...S, buffer: forget(buffer, Set(buffer.inserting.head().table)), ghost: { ...ghost, ddlDrops: ghost.ddlDrops + 1 } }
    goto(insertNextP(st1)),
  }

  // Bier.Wal.Buffer.drop/2. Called by the consumer (conTakeTx on an
  // oversized transaction); a standalone action only for tests.
  action bufDrop(tables: Set[str]): bool = all {
    bufferServes(buffer),
    goto({ ...S, buffer: forget(buffer, tables) }),
  }

  // The Buffer process dies; its ETS tables go with it. The consumer is
  // not dead yet: until the supervisor gets to it (bufRestart) a call it
  // makes exits, which it catches (conAppendFailed).
  pure def bufCrashP(st: State): State =
    { ...st, buffer: { ...st.buffer, alive: false, ring: Set(), inserting: List(), crashes: st.buffer.crashes + 1 } }

  action bufCrash = all {
    buffer.alive,
    buffer.crashes < MAX_BUFFER_CRASHES,
    goto(bufCrashP(S)),
  }

  // Bier.Wal.Supervisor (:rest_for_one) terminates the Consumer and
  // restarts both: Buffer.init/1 (generation 0, epoch nil, floor
  // :unanchored), then a fresh Consumer, which starts disconnected.
  pure def bufRestartP(st: State): State =
    { ...st,
      buffer: { ...INIT_BUFFER, crashes: st.buffer.crashes },
      consumer: { ...INIT_CONSUMER, restarts: st.consumer.restarts, slotFailures: st.consumer.slotFailures } }

  action bufRestart = all {
    not(buffer.alive),
    not(consumer.gaveUp),
    goto(bufRestartP(S)),
  }

  // ---------------------------------------------------------------------
  // Consumer (Bier.Wal.Consumer)
  // ---------------------------------------------------------------------

  pure def tablesOf(events: List[Event]): List[str] =
    events.foldl(List(), (l, e) => if (l.select(t => t == e.table).length() > 0) l else l.append(e.table))

  pure def liveBroadcasts(events: List[Event]): List[Bcast] =
    events.foldl(List(), (l, e) => l.append({ table: e.table, msg: WalEvent(e) }))

  pure def resetBroadcasts(events: List[Event], reason: str): List[Bcast] =
    tablesOf(events).foldl(List(), (l, t) => l.append({ table: t, msg: Reset(reason) }))

  // Buffer.new_generation(name, state.epoch), from handle_result/2.
  pure def bumpP(st: State): State =
    { ...st,
      buffer: newGeneration(st.buffer, st.consumer.epoch),
      ghost: { ...st.ghost, bumps: st.ghost.bumps + 1, announcedThisBump: false } }

  // for pid <- Events.table_subscribers(name), do: send(pid, {:bier_wal_reset, "stream_restarted"})
  pure def announceP(st: State): State = {
    val st1 = sendToAllTableSubs(st, Reset("stream_restarted"))
    { ...st1,
      ghost: { ...st1.ghost,
               resets: st1.ghost.resets + 1,
               doubleAnnounce: st1.ghost.doubleAnnounce or st1.ghost.announcedThisBump,
               announcedThisBump: true } }
  }

  pure def withPhase(st: State, phase: str): State = { ...st, consumer: { ...st.consumer, phase: phase } }

  // Postgrex.ReplicationConnection (auto_reconnect, sync_connect: false)
  // connects; handle_connect/1 sends IDENTIFY_SYSTEM, and handle_result/2
  // for its answer -> identified/1 -> create_slot/1. The plan's separate
  // conIdentify is merged in: the epoch cannot change in between (a
  // failover ends the connection), and a disconnect in between is the same
  // as one before. (The stream backoff only delays this step.)
  action conConnect = all {
    consumer.phase == "disconnected",
    not(consumer.gaveUp),
    goto({ ...S, consumer: { ...consumer, phase: "creating_slot", epoch: db.epoch } }),
  }

  // handle_result(%Postgrex.Error{}, ...): retry on a backoff, no bump, no
  // broadcast. Under MUTATION "reset_per_attempt", bump and announce anyway.
  pure def slotFailP(st: State): State = {
    val st1 = { ...st, consumer: { ...st.consumer, slotFailures: st.consumer.slotFailures + 1 } }
    if (MUTATION == "reset_per_attempt") {
      val st2 = announceP(bumpP(st1))
      { ...st2, ghost: { ...st2.ghost, failedEffects: st2.ghost.failedEffects + 1 } }
    } else st1
  }

  action conSlotFail = all {
    ENV.contains("slot_failure"),
    consumer.phase == "creating_slot",
    consumer.slotFailures < MAX_RESTARTS,
    MUTATION == "reset_per_attempt" implies bufferServes(buffer),
    goto(slotFailP(S)),
  }

  // handle_result(results, ...) for CREATE_REPLICATION_SLOT: the slot exists
  // (and starts at the current LSN: `next`), then Buffer.new_generation/2.
  // Under MUTATION "reset_before_bump" the announcement comes first.
  pure def slotOkP(st: State): State = {
    val st1 = { ...st, consumer: { ...st.consumer, phase: "bumped", next: st.db.log.length() } }
    if (MUTATION == "reset_before_bump") announceP(st1) else bumpP(st1)
  }

  action conSlotOk = all {
    consumer.phase == "creating_slot",
    MUTATION != "reset_before_bump" implies bufferServes(buffer),
    goto(slotOkP(S)),
  }

  // The rest of the same handle_result/2: the stream_restarted sends, then
  // START_REPLICATION.
  pure def announceRestartP(st: State): State = {
    val st1 = withPhase(st, "streaming")
    if (MUTATION == "reset_before_bump") bumpP(st1) else announceP(st1)
  }

  action conAnnounceRestart = all {
    consumer.phase == "bumped",
    MUTATION == "reset_before_bump" implies bufferServes(buffer),
    goto(announceRestartP(S)),
  }

  // handle_event(%{kind: :commit}, ...) -> deliver/4 for the next commit.
  pure def takeTxP(st: State): State = {
    val tx = st.db.log[st.consumer.next]
    val c1 = { ...st.consumer, next: st.consumer.next + 1, txEvents: tx.events }
    if (tx.oversized) {
      // deliver/4's overflow clause: forget/2 (Buffer.drop/2, its exit
      // caught), then transaction_too_large to the tables' subscribers.
      val tables = tablesOf(tx.events).foldl(Set(), (s, t) => s.union(Set(t)))
      { ...st,
        buffer: if (st.buffer.alive) forget(st.buffer, tables) else st.buffer,
        consumer: { ...c1, phase: "broadcasting", pending: resetBroadcasts(tx.events, "transaction_too_large"), txEvents: List() } }
    } else if (MUTATION == "broadcast_before_append") {
      { ...st, consumer: { ...c1, phase: "broadcasting_first", pending: liveBroadcasts(tx.events) } }
    } else {
      // retain/2 (Buffer.append/2, its exit caught), then the broadcasts.
      val atomicOk = st.buffer.alive and REPAIRS.contains("atomic_append")
      { ...st,
        buffer: if (st.buffer.alive) appendStartP(st.buffer, tx.events) else st.buffer,
        consumer: { ...c1, phase: if (atomicOk) "broadcasting" else "appending", pending: liveBroadcasts(tx.events) } }
    }
  }

  action conTakeTx = all {
    consumer.phase == "streaming",
    consumer.next < db.log.length(),
    not(bufferBusy(buffer)),
    goto(takeTxP(S)),
  }

  // retain/2's catch: the Buffer died under the call. history_evicted for
  // the transaction's tables, then the live broadcasts as usual.
  action conAppendFailed = all {
    consumer.phase == "appending",
    not(buffer.alive),
    val p = resetBroadcasts(consumer.txEvents, "history_evicted").concat(consumer.pending)
    goto({ ...S, consumer: { ...consumer, phase: "broadcasting", pending: p } }),
  }

  // One Events.broadcast_table/3 of deliver/4.
  pure def broadcastNextP(st: State): State = {
    val b = st.consumer.pending.head()
    val st1 = sendToTable(st, b.table, b.msg)
    val rest = st.consumer.pending.tail()
    val phase =
      if (rest.length() > 0) st.consumer.phase
      else if (st.consumer.phase == "broadcasting_first") "append_late"
      else "streaming"
    { ...st1, consumer: { ...st1.consumer, pending: rest, phase: phase } }
  }

  action conBroadcastNext = all {
    Set("broadcasting", "broadcasting_first").contains(consumer.phase),
    consumer.pending.length() > 0,
    goto(broadcastNextP(S)),
  }

  // MUTATION "broadcast_before_append" only: the append after the broadcasts.
  action conAppendLate = all {
    consumer.phase == "append_late",
    not(bufferBusy(buffer)),
    val atomicOk = buffer.alive and REPAIRS.contains("atomic_append")
    goto({ ...S,
           buffer: if (buffer.alive) appendStartP(buffer, consumer.txEvents) else buffer,
           consumer: { ...consumer, phase: if (atomicOk) "streaming" else "appending" } }),
  }

  pure def consumerDownP(st: State): State =
    { ...st, consumer: { ...st.consumer, phase: "disconnected", pending: List(), txEvents: List(), restarts: st.consumer.restarts + 1 } }

  // handle_disconnect/1: the connection is lost (or CopyDone). Only between
  // callbacks: a bump and its announcement, and an append and its
  // broadcasts, each run inside one callback.
  action conDisconnect = all {
    Set("creating_slot", "streaming").contains(consumer.phase),
    consumer.restarts < MAX_RESTARTS,
    goto(consumerDownP(S)),
  }

  // The consumer process dies at any point and is restarted alone
  // (:rest_for_one: the Buffer survives it).
  action conCrash = all {
    consumer.phase != "disconnected",
    consumer.restarts < MAX_RESTARTS,
    goto(consumerDownP(S)),
  }

  // ---------------------------------------------------------------------
  // Clients
  // ---------------------------------------------------------------------

  pure def setClient(st: State, s: str, c: Client): State = { ...st, clients: st.clients.set(s, c) }
  pure def setSub(st: State, s: str, sb: Sub): State = { ...st, subs: st.subs.set(s, sb) }

  // A frame reaches the client (chunk/2 succeeded). An event frame's id
  // becomes its Last-Event-ID; a reset drops it and calls for a
  // re-bootstrap; a closed frame ends the connection.
  pure def deliver(st: State, s: str, f: Frame): State = {
    val c = st.clients.get(s)
    match f {
      | EventFrame(ef) =>
        val st1 = setClient(st, s, { ...c, received: c.received.union(Set(ef.event)), lastFrame: f,
                                     lastId: ResumeFrom({ cursor: ef.event.cursor, epoch: ef.stampedEpoch }) })
        if (ef.stampedEpoch != ef.event.epoch) { ...st1, ghost: { ...st1.ghost, s3Bad: true } } else st1
      | ResetFrame(_r) =>
        setClient(st, s, { ...c, received: Set(), needsBootstrap: true, lastId: NoResume, lastFrame: f })
      | ClosedFrame(_r) =>
        setClient(st, s, { ...c, lastFrame: f, connected: false, stopped: true })
      | NoFrame => st
    }
  }

  // The epoch an event frame's id is stamped with: the subscriber's own view
  // (sub.epoch, as deliver_wal_event/7 and replay/4 do), or under the
  // "event_epoch" repair the epoch the event was produced in.
  pure def stampOf(e: Event, subEpoch: int): int =
    if (REPAIRS.contains("event_epoch")) e.epoch else subEpoch

  // A live frame (written from loop/6), checked for commit order (S6).
  pure def deliverLive(st: State, s: str, e: Event, epoch: int): State = {
    val st1 = deliver(st, s, EventFrame({ event: e, stampedEpoch: stampOf(e, epoch) }))
    val c = st1.clients.get(s)
    val outOfOrder = c.liveHigh != NO_EVENT and logLt(e, c.liveHigh)
    val st2 = setClient(st1, s, { ...c, liveHigh: if (c.liveHigh == NO_EVENT or logLt(c.liveHigh, e)) e else c.liveHigh })
    if (outOfOrder) { ...st2, ghost: { ...st2.ghost, s6Bad: true } } else st2
  }

  // The client's bootstrapping read (a plain GET of its tables): on its
  // first stream at any point after the 200 and preamble arrived, and after
  // every reset.
  action cliBootstrap(s: str): bool = {
    val c = clients.get(s)
    all {
      c.connected,
      subs.get(s).pc != "idle",
      c.bootstrapAt == -1 or c.needsBootstrap,
      goto(setClient(S, s, { ...c, bootstrapAt: db.log.length(), needsBootstrap: false })),
    }
  }

  // The client goes away (or the network does). The stream process notices
  // on its next write; nothing it writes after this reaches the client.
  action cliDisconnect(s: str): bool = {
    val c = clients.get(s)
    all {
      c.connected,
      goto(releaseP(setClient(S, s, { ...c, connected: false }), s)),
    }
  }

  // ---------------------------------------------------------------------
  // Subscribers (Bier.Events: stream/6, resume/3, replay/4, loop/6, release/1)
  // ---------------------------------------------------------------------

  pure val TABLE_ORDER: List[str] = TABLES.fold(List(), (l, t) => l.append(t))

  // MUTATION "replay_before_register": a stream that has a replay to do
  // (a Last-Event-ID) registers after it instead of before. A stream with
  // none has no replay to put first, and registers where the design (or the
  // "register_before_preamble" repair) says, so that the mutation check
  // measures this step and not F1.
  pure def defers(sb: Sub): bool = MUTATION == "replay_before_register" and sb.resume != NoResume

  // Where the subscriber reads the epoch from, and where it goes once its
  // resume is over.
  pure def epochReadFrom(sb: Sub): str = if (defers(sb)) "preamble_sent" else "registered"
  pure def afterResume(sb: Sub): str = if (defers(sb)) "registering" else "live"

  pure def register(st: State, s: str): State =
    { ...st, registry: st.registry.union(st.subs.get(s).tables.map(t => { sub: s, table: t })) }

  // End the resume part with a bier:reset frame (replay/4's {:reset, reason}).
  pure def resumeResetP(st: State, s: str, reason: str): State = {
    val st1 = deliver(st, s, ResetFrame(reason))
    setSub(st1, s, { ...st1.subs.get(s), pc: afterResume(st1.subs.get(s)), replayDone: true })
  }

  // handle/2 passed every check (auth, feed_available/2 as long as the feed
  // is not stopped, negotiate/1), then stream/6 sent the 200 and the
  // preamble. A new stream is a new process: an empty mailbox. The client
  // resumes with its Last-Event-ID; with none on a reconnect it must
  // re-bootstrap. With the "register_before_preamble" repair the stream
  // registers in the same step.
  action subConnectOf(s: str, tables: Set[str]): bool = {
    val c = clients.get(s)
    val sb = subs.get(s)
    all {
      sb.pc == "idle",
      not(c.connected),
      not(c.stopped),
      not(feedStopped),
      c.connects <= MAX_RECONNECTS,
      c.connects == 0 or tables == c.tables,
      val c1 = { ...c, tables: tables, connected: true, connects: c.connects + 1, lastFrame: NoFrame,
                 liveHigh: NO_EVENT,
                 needsBootstrap: c.needsBootstrap or (c.connects > 0 and c.lastId == NoResume) }
      val sb1 = { ...IDLE_SUB, inc: sb.inc + 1, pc: "preamble_sent", tables: tables, resume: c.lastId }
      val st1 = setSub(setClient(S, s, c1), s, sb1)
      goto(if (REPAIRS.contains("register_before_preamble") and not(defers(sb1)))
             setSub(register(st1, s), s, { ...sb1, pc: "registered" })
           else st1),
    }
  }

  action subConnect(s: str): bool = {
    val c = clients.get(s)
    nondet tables = TABLES.powerset().exclude(Set(Set())).oneOf()
    subConnectOf(s, if (c.connects == 0) tables else c.tables)
  }

  // Events.Registry.register_table/3 for each subscribed table.
  action subRegister(s: str): bool = {
    val sb = subs.get(s)
    all {
      sb.pc == (if (defers(sb)) "registering" else "preamble_sent"),
      defers(sb) or not(REPAIRS.contains("register_before_preamble")),
      goto(setSub(register(S, s), s, { ...sb, pc: if (defers(sb)) "live" else "registered" })),
    }
  }

  // wal_epoch/2: Buffer.epoch/1, nil when the Buffer cannot answer.
  action subReadEpoch(s: str): bool = {
    val sb = subs.get(s)
    all {
      sb.pc == epochReadFrom(sb),
      not(buffer.alive and bufferBusy(buffer)),
      goto(setSub(S, s, { ...sb, pc: "epoch_read", epoch: if (buffer.alive) buffer.epoch else 0 })),
    }
  }

  // The feed flag, checked again after registering; then resume/3: no
  // Last-Event-ID means the live head. Under MUTATION
  // "skip_post_register_check" the flag is not looked at.
  action subCheckFlag(s: str): bool = {
    val sb = subs.get(s)
    all {
      sb.pc == "epoch_read",
      goto(
        if (feedStopped and MUTATION != "skip_post_register_check") {
          val st1 = deliver(S, s, ClosedFrame("feed_stopped"))
          releaseP(st1, s)
        } else if (sb.resume == NoResume) {
          setSub(S, s, { ...sb, pc: afterResume(sb), replayDone: true })
        } else {
          setSub(S, s, { ...sb, pc: "flag_checked" })
        }),
    }
  }

  // replay_from_buffer/4's Buffer.generation/1 (an exit is a reset).
  action subReadGeneration(s: str): bool = {
    val sb = subs.get(s)
    all {
      sb.pc == "flag_checked",
      not(buffer.alive and bufferBusy(buffer)),
      goto(
        if (not(buffer.alive)) resumeResetP(S, s, "stream_restarted")
        else setSub(S, s, { ...sb, pc: "generation_read", generation: buffer.generation })),
    }
  }

  pure def resumeOf(sb: Sub): { cursor: Cursor, epoch: int } =
    match sb.resume { | ResumeFrom(r) => r | NoResume => { cursor: { lsn: -1, seq: -1 }, epoch: 0 } }

  // replay_after/5's first GenServer.call(server, plan).
  action subPlan(s: str): bool = {
    val sb = subs.get(s)
    val r = resumeOf(sb)
    all {
      sb.pc == "generation_read",
      not(buffer.alive and bufferBusy(buffer)),
      goto(
        if (not(buffer.alive)) resumeResetP(S, s, "stream_restarted")
        else match replayPlan(buffer, sb.tables, r.cursor, r.epoch, sb.generation) {
          | PlanReset(reason) => resumeResetP(S, s, reason)
          | PlanOk =>
            setSub(S, s, { ...sb, pc: "traversing",
                           todo: TABLE_ORDER.select(t => sb.tables.contains(t)),
                           gathered: Set(),
                           planned: sb.tables.map(t => entriesAfter(buffer, t, r.cursor)).flatten(),
                           limit: if (REPAIRS.contains("snapshot_replay")) maxCursor(buffer.ring) else sb.limit })
        }),
    }
  }

  // traverse/4: collect_after/4 for one table, straight from ETS in the
  // subscriber's process, while the Buffer may be writing. A vanished
  // table (the Buffer died) is a reset.
  action subTraverseNext(s: str): bool = {
    val sb = subs.get(s)
    val r = resumeOf(sb)
    all {
      sb.pc == "traversing",
      sb.todo.length() > 0,
      goto(
        if (not(buffer.alive)) resumeResetP(S, s, "stream_restarted")
        else setSub(S, s, { ...sb, todo: sb.todo.tail(),
                            gathered: sb.gathered.union(entriesAfter(buffer, sb.todo.head(), r.cursor)) })),
    }
  }

  // replay_after/5's second plan call, after the traversal; then the
  // collected entries, sorted. Skipped under MUTATION "no_second_plan".
  action subReplan(s: str): bool = {
    val sb = subs.get(s)
    val r = resumeOf(sb)
    // Under the "snapshot_replay" repair, only entries up to the newest one
    // retained at the first plan call are replayed: every later one was
    // appended after this stream registered and arrives live.
    val kept = if (REPAIRS.contains("snapshot_replay")) sb.gathered.filter(e => not(cursorLt(sb.limit, e.cursor))) else sb.gathered
    val ok = setSub(S, s, { ...sb, pc: "writing_replay", replayed: sortEvents(kept), written: 0, limit: IDLE_SUB.limit })
    all {
      sb.pc == "traversing",
      sb.todo.length() == 0,
      MUTATION != "no_second_plan" implies not(buffer.alive and bufferBusy(buffer)),
      goto(
        if (MUTATION == "no_second_plan") ok
        else if (not(buffer.alive)) resumeResetP(S, s, "stream_restarted")
        else match replayPlan(buffer, sb.tables, r.cursor, r.epoch, sb.generation) {
          | PlanReset(reason) => resumeResetP(S, s, reason)
          | PlanOk => ok
        }),
    }
  }

  // replay/4's Enum.reduce_while: one replayed frame per step, its id
  // stamped with sub.epoch; then on to loop/6.
  action subWriteReplayNext(s: str): bool = {
    val sb = subs.get(s)
    all {
      sb.pc == "writing_replay",
      goto(
        if (sb.written < sb.replayed.length()) {
          val st1 = deliver(S, s, EventFrame({ event: sb.replayed[sb.written], stampedEpoch: stampOf(sb.replayed[sb.written], sb.epoch) }))
          setSub(st1, s, { ...sb, written: sb.written + 1 })
        } else {
          setSub(S, s, { ...sb, pc: afterResume(sb), replayDone: true, replayed: List(), gathered: Set(), planned: Set(), written: 0 })
        }),
    }
  }

  // loop/6 receives the next message.
  action subReceive(s: str): bool = {
    val sb = subs.get(s)
    all {
      sb.pc == "live",
      sb.mailbox.length() > 0,
      val sb1 = { ...sb, mailbox: sb.mailbox.tail() }
      match sb.mailbox.head() {
        // Only what this subscription asked for is written.
        | WalEvent(e) =>
          goto(if (sb.tables.contains(e.table)) deliverLive(setSub(S, s, sb1), s, e, sb.epoch) else setSub(S, s, sb1))
        // deliver_reset/7: a stream_restarted re-reads the epoch first.
        | Reset(reason) => all {
            reason == "stream_restarted" implies not(buffer.alive and bufferBusy(buffer)),
            val epoch = if (reason != "stream_restarted") sb.epoch else if (buffer.alive) buffer.epoch else 0
            goto(deliver(setSub(S, s, { ...sb1, epoch: epoch }), s, ResetFrame(reason))),
          }
        // close_with(conn, :feed_stopped, ...)
        | FeedStopped =>
          goto(releaseP(deliver(setSub(S, s, sb1), s, ClosedFrame("feed_stopped")), s))
      },
    }
  }

  // The server ends the stream on its own: token expiry, revocation, a
  // subscriber past the high-water mark. The client reconnects with its
  // Last-Event-ID.
  action subServerClose(s: str): bool = {
    val sb = subs.get(s)
    val c = clients.get(s)
    all {
      ENV.contains("server_close"),
      sb.pc != "idle",
      goto(releaseP(setClient(S, s, { ...c, connected: false }), s)),
    }
  }

  // finish/4 -> release/1: unregister every table, drop the mailbox. (The
  // process itself goes away: table streams send Connection: close.) The
  // plan's separate subRelease step is merged into every ending: an ended
  // stream still registered only receives sends that reach no client, and
  // the next stream is a new process (`inc`), so nothing observes the
  // difference.
  pure def releaseP(st: State, s: str): State =
    { ...setSub(st, s, { ...IDLE_SUB, inc: st.subs.get(s).inc }), registry: st.registry.filter(r => r.sub != s) }

  // ---------------------------------------------------------------------
  // The give-up: Bier.Wal.Supervisor and Bier.Wal.Watcher
  // ---------------------------------------------------------------------

  // Bier.Wal.Supervisor exhausts its restart budget and, being
  // restart: :temporary, is gone for good with its Buffer and Consumer.
  // ("May happen at any point": restarts are not counted against a budget.)
  action supGiveUp = all {
    ENV.contains("give_up"),
    walSup.alive,
    goto({ ...S,
           walSup: { alive: false },
           buffer: { ...buffer, alive: false, ring: Set(), inserting: List() },
           consumer: { ...consumer, phase: "disconnected", pending: List(), txEvents: List(), gaveUp: true } }),
  }

  // feed_stopped/2: Bier.Wal.mark_feed_stopped/1 first ...
  action watSetFlag = all {
    not(walSup.alive),
    watcher.phase == (if (MUTATION == "announce_before_flag") "told" else "watching"),
    goto({ ...S, feedStopped: true,
           watcher: { ...watcher, phase: if (MUTATION == "announce_before_flag") "done" else "flagged" } }),
  }

  // ... then Events.Registry.table_subscribers/1 ...
  action watSnapshotSubscribers = all {
    not(walSup.alive),
    watcher.phase == (if (MUTATION == "announce_before_flag") "watching" else "flagged"),
    val found = SUBS.filter(s => registry.exists(r => r.sub == s)).map(s => { sub: s, inc: subs.get(s).inc })
    goto({ ...S, watcher: { phase: "announcing", toTell: found } }),
  }

  // ... and send(pid, :bier_wal_feed_stopped) to each. A message to a stream
  // that has since ended (its process gone) is lost.
  action watTellNextOf(x: { sub: str, inc: int }): bool = all {
    watcher.phase == "announcing",
    watcher.toTell.contains(x),
    val sb = subs.get(x.sub)
    val st1 = { ...S, watcher: { ...watcher, toTell: watcher.toTell.exclude(Set(x)) } }
    goto(if (sb.inc == x.inc and sb.pc != "idle") pushMsg(st1, x.sub, FeedStopped) else st1),
  }

  action watTellNext = any {
    all {
      watcher.phase == "announcing",
      watcher.toTell == Set(),
      goto({ ...S, watcher: { ...watcher, phase: if (MUTATION == "announce_before_flag") "told" else "done" } }),
    },
    nondet x = watcher.toTell.oneOf()
    watTellNextOf(x),
  }

  action watcherStep = any {
    supGiveUp,
    watSetFlag,
    watSnapshotSubscribers,
    watTellNext,
  }

  // ---------------------------------------------------------------------
  // Step
  // ---------------------------------------------------------------------
  action consumerStep = any {
    conConnect,
    conSlotFail,
    conSlotOk,
    conAnnounceRestart,
    conTakeTx,
    conAppendFailed,
    conBroadcastNext,
    conAppendLate,
    conDisconnect,
    conCrash,
  }

  action bufferStep = any {
    bufInsertNext,
    bufRelationChange,
    bufCrash,
    bufRestart,
  }

  action subscriberStep(s: str): bool = any {
    subConnect(s),
    subRegister(s),
    subReadEpoch(s),
    subCheckFlag(s),
    subReadGeneration(s),
    subPlan(s),
    subTraverseNext(s),
    subReplan(s),
    subWriteReplayNext(s),
    subReceive(s),
    subServerClose(s),
  }

  action clientStep(s: str): bool = any {
    cliBootstrap(s),
    cliDisconnect(s),
  }

  // Everything has come to rest: every commit made, the consumer caught up
  // (or gone with a give-up), no append in flight, every stream idle or
  // live with an empty mailbox, the Watcher idle or done.
  val quiescent: bool = and {
    db.log.length() == MAX_TXS,
    consumer.gaveUp or (consumer.phase == "streaming" and consumer.next == db.log.length()),
    not(bufferBusy(buffer)),
    buffer.alive or consumer.gaveUp,
    SUBS.forall(s => subs.get(s).pc == "idle" or (subs.get(s).pc == "live" and subs.get(s).mailbox.length() == 0)),
    Set("watching", "done").contains(watcher.phase),
    walSup.alive or watcher.phase == "done",
  }

  // A stutter allowed only at rest, so that TLC's deadlock check (run on the
  // exported TLA+, see README) reports exactly the states where some process
  // is stuck before the behaviour has come to rest.
  action idleAtQuiescence = all { quiescent, goto(S) }

  action step = any {
    dbCommit,
    dbFailover,
    bufferStep,
    consumerStep,
    watcherStep,
    nondet s = SUBS.oneOf()
    any { subscriberStep(s), clientStep(s) },
    idleAtQuiescence,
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

  // S4: once the Watcher has finished announcing, every registered table
  // subscriber holds feed_stopped, or has its post-registration flag check
  // still ahead. (An ended stream is unregistered in the same step.)
  val s4_nobodyLeftOnStoppedFeed: bool =
    watcher.phase == "done" implies SUBS.forall(s => {
      val sb = subs.get(s)
      registry.exists(r => r.sub == s) implies or {
        sb.mailbox.indices().exists(i => sb.mailbox[i] == FeedStopped),
        Set("registered", "epoch_read").contains(sb.pc),
      }
    })

  // S5: a failed slot attempt neither bumps nor announces, and each bump is
  // announced at most once (a consumer that dies between the two leaves a
  // bump nobody announced; the next restart's announcement covers it).
  val s5_resetsFollowRestarts: bool = and {
    not(ghost.doubleAnnounce),
    ghost.failedEffects == 0,
    ghost.resets <= ghost.bumps,
  }

  // ---------------------------------------------------------------------
  // Safety properties (see formal/README.md, "Properties")
  // ---------------------------------------------------------------------

  // Every committed, deliverable event of `c`'s tables from its bootstrap on.
  pure def owedEvents(st: State, c: Client): Set[Event] =
    st.db.log.indices()
      .filter(i => i >= c.bootstrapAt and not(st.db.log[i].oversized))
      .map(i => listToSet(st.db.log[i].events))
      .flatten()
      .filter(e => c.tables.contains(e.table))

  // S1, no silent gap. For a client that has bootstrapped and has not been
  // told to re-bootstrap since (a reset clears `received`): every owed event
  // that comes before (in commit order) an event it received, it received
  // too. A client told feed_stopped has stopped and is not judged.
  val s1_noSilentGap: bool =
    SUBS.forall(s => {
      val c = clients.get(s)
      (c.bootstrapAt >= 0 and not(c.needsBootstrap) and not(c.stopped)) implies
        owedEvents(S, c).forall(e => c.received.exists(r => logLt(e, r)) implies c.received.contains(e))
    })

  // S2a: a replay about to be written holds every entry that was in the
  // Buffer after the cursor, for the subscriber's tables, at its first plan.
  val s2a_replayHasPlannedEntries: bool =
    SUBS.forall(s => {
      val sb = subs.get(s)
      sb.pc == "writing_replay" implies sb.planned.subseteq(listToSet(sb.replayed))
    })

  // S2b: a replay about to be written has no hole: no committed event of the
  // subscriber's tables lies between the resume cursor and a replayed event
  // (in the same epoch) without being replayed itself.
  val s2b_replayPrefixClosed: bool =
    SUBS.forall(s => {
      val sb = subs.get(s)
      val r = resumeOf(sb)
      val replayed = listToSet(sb.replayed)
      sb.pc == "writing_replay" implies
        db.log.indices().filter(i => not(db.log[i].oversized)).forall(i =>
          db.log[i].events.indices().forall(j => {
            val e = db.log[i].events[j]
            (sb.tables.contains(e.table) and cursorLt(r.cursor, e.cursor) and
             replayed.exists(x => x.epoch == e.epoch and cursorLt(e.cursor, x.cursor)))
              implies replayed.contains(e)
          }))
    })

  // S3: every id: carries the epoch of the stream its event came from.
  // (Checked as each frame is written: `ghost.s3Bad`.)
  val s3_epochsMatch: bool = not(ghost.s3Bad)

  // S6: after its replay, a subscriber writes live frames in commit order.
  // (Checked as each live frame is written: `ghost.s6Bad`.)
  val s6_liveInOrder: bool = not(ghost.s6Bad)

  val safety: bool = and {
    s1_noSilentGap,
    s2a_replayHasPlannedEntries,
    s2b_replayPrefixClosed,
    s3_epochsMatch,
    s4_nobodyLeftOnStoppedFeed,
    s5_resetsFollowRestarts,
    s6_liveInOrder,
  }

  // ---------------------------------------------------------------------
  // Witnesses: each must be reachable (checking not(w) must fail), or the
  // properties above may hold only because nothing happens.
  // ---------------------------------------------------------------------
  pure val RESUMING: Set[str] = Set("registered", "epoch_read", "flag_checked", "generation_read", "traversing", "writing_replay")

  val w_replayReturnedEntries: bool =
    SUBS.exists(s => subs.get(s).pc == "writing_replay" and subs.get(s).replayed.length() > 0)

  val w_evictionDuringReplay: bool =
    SUBS.exists(s => {
      val sb = subs.get(s)
      sb.pc == "traversing" and buffer.alive and sb.planned.exists(e => not(buffer.ring.contains(e)))
    })

  val w_restartDuringResume: bool =
    SUBS.exists(s => {
      val sb = subs.get(s)
      sb.resume != NoResume and RESUMING.contains(sb.pc) and
        sb.mailbox.indices().exists(i => sb.mailbox[i] == Reset("stream_restarted"))
    })

  val w_giveUpDuringRegistration: bool =
    Set("announcing", "done").contains(watcher.phase) and
      SUBS.exists(s => Set("preamble_sent", "registered", "epoch_read").contains(subs.get(s).pc))

  val w_clientReconnected: bool =
    SUBS.exists(s => clients.get(s).connects > 1 and clients.get(s).connected)

  val w_duplicateDelivered: bool =
    SUBS.exists(s => {
      val sb = subs.get(s)
      sb.pc == "live" and clients.get(s).received.exists(e => sb.mailbox.indices().exists(i => sb.mailbox[i] == WalEvent(e)))
    })

  // ---------------------------------------------------------------------
  // Liveness (checked with TLC under weak fairness)
  // ---------------------------------------------------------------------
  val vars = (db, buffer, consumer, registry, subs, ghost, feedStopped, clients, walSup, watcher)

  // Weak fairness of every Consumer, Buffer, Subscriber and Watcher step.
  // None on the environment: dbCommit, dbFailover, conSlotFail,
  // conDisconnect, conCrash, bufCrash, bufRelationChange, supGiveUp,
  // subConnect, subServerClose, cliDisconnect, cliBootstrap may always
  // decline to happen.
  temporal fairness: bool = and {
    weakFair(conConnect, vars),
    weakFair(conSlotOk, vars),
    weakFair(conAnnounceRestart, vars),
    weakFair(conTakeTx, vars),
    weakFair(conAppendFailed, vars),
    weakFair(conBroadcastNext, vars),
    weakFair(conAppendLate, vars),
    weakFair(bufInsertNext, vars),
    weakFair(bufRestart, vars),
    weakFair(watSetFlag, vars),
    weakFair(watSnapshotSubscribers, vars),
    weakFair(watTellNext, vars),
    SUBS.forall(s => and {
      weakFair(subRegister(s), vars),
      weakFair(subReadEpoch(s), vars),
      weakFair(subCheckFlag(s), vars),
      weakFair(subReadGeneration(s), vars),
      weakFair(subPlan(s), vars),
      weakFair(subTraverseNext(s), vars),
      weakFair(subReplan(s), vars),
      weakFair(subWriteReplayNext(s), vars),
      weakFair(subReceive(s), vars),
    }),
  }

  // L1 (stated without fairness): once the feed is flagged stopped, every
  // table subscription eventually ends (and is unregistered).
  temporal l1_unfair: bool = always(feedStopped implies eventually(registry == Set()))

  temporal l1_stoppedFeedEndsStreams: bool = fairness implies l1_unfair

  pure val STREAMING: Set[str] = Set("streaming", "appending", "broadcasting", "broadcasting_first", "append_late")

  def liveAndStreaming(s: str): bool =
    subs.get(s).pc == "live" and not(consumer.gaveUp) and STREAMING.contains(consumer.phase)

  // Everything owed to the client has reached it, or it has been told to
  // re-bootstrap (or it has not bootstrapped yet).
  def caughtUpOrReset(s: str): bool = {
    val c = clients.get(s)
    c.bootstrapAt < 0 or c.needsBootstrap or owedEvents(S, c).subseteq(c.received)
  }

  // L2 (stated without fairness): a subscriber that, from some point on,
  // stays live while the consumer stays streaming ends up with every owed
  // event, or with a reset.
  temporal l2_unfair: bool =
    SUBS.forall(s => eventually(always(liveAndStreaming(s))) implies eventually(always(caughtUpOrReset(s))))

  temporal l2_eventsDeliveredOrReset: bool = fairness implies l2_unfair
}


// -----------------------------------------------------------------------
// The plan's two instances (README, "Bounds checked"). The focused
// configurations, single repairs and mutations are in configs/: Quint
// serialises every instance of a file on each run, and too many in one file
// overflow it.
// -----------------------------------------------------------------------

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
    REPAIRS = Set(),
    ENV = Set("oversized", "dup_tables", "ddl", "slot_failure", "server_close", "give_up")
  ).*
}

module wal_feed_tiny_repaired {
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
    REPAIRS = Set("snapshot_replay", "register_before_preamble", "event_epoch"),
    ENV = Set("oversized", "dup_tables", "ddl", "slot_failure", "server_close", "give_up")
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
    REPAIRS = Set(),
    ENV = Set("oversized", "dup_tables", "ddl", "slot_failure", "server_close", "give_up")
  ).*
}

module wal_feed_small_repaired {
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
    REPAIRS = Set("snapshot_replay", "register_before_preamble", "event_epoch"),
    ENV = Set("oversized", "dup_tables", "ddl", "slot_failure", "server_close", "give_up")
  ).*
}
