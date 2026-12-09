#!/bin/sh
# The liveness runs behind formal/README.md's "Liveness" section.
set -e
cd "$(dirname "$0")/.."

JAR="$HOME/.quint/apalache-dist-0.62.4/apalache/lib/apalache.jar"

# noDeadlockBeforeQuiescence: Quint's TLC backend always passes -deadlock, so
# capture the TLA+ it generates and run TLC on it directly, deadlock checking
# on. idleAtQuiescence is the only step left at rest, so a deadlock TLC
# reports is a state where the feed got stuck before it came to rest.
for main in wf_core wf_core_repaired wf_subs_repaired; do
  python3 scripts/export_tla.py "$main" || python3 scripts/export_tla.py "$main"
  rm -rf states/tlc-meta && mkdir -p states/tlc-meta
  java -Xmx12G -XX:+UseParallelGC -cp "$JAR" tlc2.TLC -workers auto \
    -metadir states/tlc-meta -config "states/tla/$main.quint.cfg" \
    "states/tla/$main.tla" > "states/$main.deadlock.log" 2>&1 \
    && echo "$main noDeadlockBeforeQuiescence: PASS" \
    || echo "$main noDeadlockBeforeQuiescence: FAIL (see states/$main.deadlock.log)"
  grep -E "distinct states found|depth of the complete" "states/$main.deadlock.log" | tail -2
  rm -rf states/tlc-meta
done

# Without fairness both must fail: a stutter forever is a behaviour. L1 needs
# a give-up to say anything, so it runs on wf_giveup (the core plus the
# give-up); in wf_core the feed is never stopped and L1 holds vacuously.
python3 scripts/check.py --temporal wf_giveup:l1_unfair wf_core:l2_unfair

# Under weak fairness of every internal action.
python3 scripts/check.py --temporal \
  wf_giveup:l1_stoppedFeedEndsStreams wf_core:l2_eventsDeliveredOrReset \
  wf_giveup_repaired:l1_stoppedFeedEndsStreams wf_giveup_repaired:l2_eventsDeliveredOrReset \
  wf_core_repaired:l2_eventsDeliveredOrReset \
  wf_subs_repaired:l1_stoppedFeedEndsStreams wf_subs_repaired:l2_eventsDeliveredOrReset
