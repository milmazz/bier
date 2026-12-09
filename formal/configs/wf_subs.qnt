// Focused configuration wf_subs and its repaired twin. See formal/README.md.

module wf_subs {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1", "s2"),
    MAX_TXS = 2,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 1,
    MAX_RESTARTS = 0,
    MAX_BUFFER_CRASHES = 0,
    MAX_RECONNECTS = 0,
    EPOCHS = Set(1),
    MUTATION = "none",
    REPAIRS = Set(),
    ENV = Set("give_up")
  ).* from "../wal_feed"
}

module wf_subs_repaired {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1", "s2"),
    MAX_TXS = 2,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 1,
    MAX_RESTARTS = 0,
    MAX_BUFFER_CRASHES = 0,
    MAX_RECONNECTS = 0,
    EPOCHS = Set(1),
    MUTATION = "none",
    REPAIRS = Set("snapshot_replay", "register_before_preamble", "event_epoch"),
    ENV = Set("give_up")
  ).* from "../wal_feed"
}
