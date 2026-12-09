// Mutation checks: one design step broken per instance, on the repaired design
// without "event_epoch" (which would make S3 hold by construction, and S3 is
// what reset_before_bump must break). skip_post_register_check also leaves out
// "register_before_preamble": the model merges feed_available/2 into the
// stream's first step, so with that repair registration would coincide with
// the first flag check and the second check could never matter, whereas in
// the code authorization runs in between. See formal/README.md.

module wal_feed_mut_no_second_plan {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 3,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 1,
    MAX_RESTARTS = 0,
    MAX_BUFFER_CRASHES = 0,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1),
    MUTATION = "no_second_plan",
    REPAIRS = Set("snapshot_replay", "register_before_preamble"),
    ENV = Set("oversized")
  ).* from "../wal_feed"
}

module wal_feed_mut_announce_before_flag {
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
    MUTATION = "announce_before_flag",
    REPAIRS = Set("snapshot_replay", "register_before_preamble"),
    ENV = Set("give_up")
  ).* from "../wal_feed"
}

module wal_feed_mut_skip_post_register_check {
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
    MUTATION = "skip_post_register_check",
    REPAIRS = Set("snapshot_replay"),
    ENV = Set("give_up")
  ).* from "../wal_feed"
}

module wal_feed_mut_replay_before_register {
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
    MUTATION = "replay_before_register",
    REPAIRS = Set("snapshot_replay", "register_before_preamble"),
    ENV = Set()
  ).* from "../wal_feed"
}

module wal_feed_mut_reset_per_attempt {
  import wal_feed(
    TABLES = Set("A", "B"),
    SUBS = Set("s1"),
    MAX_TXS = 2,
    MAX_TX_EVENTS = 2,
    RING_LIMIT = 1,
    MAX_RESTARTS = 1,
    MAX_BUFFER_CRASHES = 0,
    MAX_RECONNECTS = 1,
    EPOCHS = Set(1),
    MUTATION = "reset_per_attempt",
    REPAIRS = Set("snapshot_replay", "register_before_preamble"),
    ENV = Set("slot_failure")
  ).* from "../wal_feed"
}

module wal_feed_mut_reset_before_bump {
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
    MUTATION = "reset_before_bump",
    REPAIRS = Set("snapshot_replay", "register_before_preamble"),
    ENV = Set()
  ).* from "../wal_feed"
}

module wal_feed_mut_broadcast_before_append {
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
    MUTATION = "broadcast_before_append",
    REPAIRS = Set("snapshot_replay", "register_before_preamble"),
    ENV = Set()
  ).* from "../wal_feed"
}
