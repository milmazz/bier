// Focused configuration wf_restarts and its repaired twin. See formal/README.md.

module wf_restarts {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 2,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 1,
    MAX_RESTARTS = 1,
    MAX_BUFFER_CRASHES = 0,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1, 2),
    MUTATION = "none",
    REPAIRS = Set(),
    ENV = Set("slot_failure")
  ).* from "../wal_feed"
}

module wf_restarts_repaired {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 2,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 1,
    MAX_RESTARTS = 1,
    MAX_BUFFER_CRASHES = 0,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1, 2),
    MUTATION = "none",
    REPAIRS = Set("snapshot_replay", "register_before_preamble", "event_epoch"),
    ENV = Set("slot_failure")
  ).* from "../wal_feed"
}
