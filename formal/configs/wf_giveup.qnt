// Focused configuration wf_giveup (the core plus the give-up, for L1) and its repaired twin. See formal/README.md.

module wf_giveup {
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
    REPAIRS = Set(),
    ENV = Set("give_up")
  ).* from "../wal_feed"
}

module wf_giveup_repaired {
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
    REPAIRS = Set("snapshot_replay", "register_before_preamble", "event_epoch"),
    ENV = Set("give_up")
  ).* from "../wal_feed"
}
