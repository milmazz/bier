// Focused configuration wf_crash and its repaired twin. See formal/README.md.

module wf_crash {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 2,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 1,
    MAX_RESTARTS = 0,
    MAX_BUFFER_CRASHES = 1,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1),
    MUTATION = "none",
    REPAIRS = Set(),
    ENV = Set()
  ).* from "../wal_feed"
}

module wf_crash_repaired {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 2,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 1,
    MAX_RESTARTS = 0,
    MAX_BUFFER_CRASHES = 1,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1),
    MUTATION = "none",
    REPAIRS = Set("snapshot_replay", "register_before_preamble", "event_epoch"),
    ENV = Set()
  ).* from "../wal_feed"
}
