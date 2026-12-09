// One assumed repair at a time, to tell which finding blocks which property. See formal/README.md.

module wf_txs_atomic {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 3,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 2,
    MAX_RESTARTS = 0,
    MAX_BUFFER_CRASHES = 0,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1),
    MUTATION = "none",
    REPAIRS = Set("atomic_append", "register_before_preamble"),
    ENV = Set()
  ).* from "../wal_feed"
}

module wf_txs_snapshot {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 3,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 2,
    MAX_RESTARTS = 0,
    MAX_BUFFER_CRASHES = 0,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1),
    MUTATION = "none",
    REPAIRS = Set("snapshot_replay"),
    ENV = Set()
  ).* from "../wal_feed"
}

module wf_core_register {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 2,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 1,
    MAX_RESTARTS = 0,
    MAX_BUFFER_CRASHES = 0,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1),
    MUTATION = "none",
    REPAIRS = Set("register_before_preamble"),
    ENV = Set()
  ).* from "../wal_feed"
}
