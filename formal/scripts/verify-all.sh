#!/bin/sh
# Every exhaustive safety run behind formal/README.md's Results table, in the
# order they were run. Each prints one summary line; logs go to states/.
# Expect it to take a few hours: see the wall times in the README.
set -e
cd "$(dirname "$0")/.."

PROPS="s1_noSilentGap s2a_replayHasPlannedEntries s2b_replayPrefixClosed s3_epochsMatch s4_nobodyLeftOnStoppedFeed s5_resetsFollowRestarts s6_liveInOrder"

# The design as it stands: each property on its own.
for main in wf_core wf_restarts wf_crash wf_txs wf_env wf_faults wf_subs; do
  for p in $PROPS; do
    python3 scripts/check.py "$main:$p"
  done
done

# With the assumed repairs: all seven at once.
for main in wf_core wf_restarts wf_crash wf_txs wf_env wf_faults wf_subs; do
  python3 scripts/check.py "${main}_repaired:safety"
done

# One repair at a time.
python3 scripts/check.py wf_core_register:s1_noSilentGap wf_txs_atomic:s1_noSilentGap wf_txs_snapshot:s1_noSilentGap

# The plan's own instances, capped at 30 minutes.
python3 scripts/check.py wal_feed_tiny:s1_noSilentGap wal_feed_tiny_repaired:safety wal_feed_small_repaired:safety
