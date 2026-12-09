#!/bin/sh
# Every exhaustive safety run behind formal/README.md's Results and Mutation
# checks tables. Each prints one summary line; logs go to states/
# Expect it to take a few hours: see the wall times in the README.
set -e  # check.py exits 0 whatever the verdict; read its lines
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

# Witnesses: each not(w) must FAIL, i.e. the situation is reachable.
python3 scripts/check.py "wf_core:not(w_replayReturnedEntries)" "wf_core:not(w_clientReconnected)" \
  "wf_core:not(w_duplicateDelivered)" "wf_txs:not(w_evictionDuringReplay)" \
  "wf_restarts:not(w_restartDuringResume)" "wf_env:not(w_giveUpDuringRegistration)"

# Mutation checks: each must FAIL (broadcast_before_append passes S6 and
# fails S1; see the README).
python3 scripts/check.py wal_feed_mut_no_second_plan:s2a_replayHasPlannedEntries \
  wal_feed_mut_announce_before_flag:s4_nobodyLeftOnStoppedFeed \
  wal_feed_mut_skip_post_register_check:s4_nobodyLeftOnStoppedFeed \
  wal_feed_mut_replay_before_register:s1_noSilentGap \
  wal_feed_mut_reset_per_attempt:s5_resetsFollowRestarts \
  wal_feed_mut_reset_before_bump:s3_epochsMatch \
  wal_feed_mut_broadcast_before_append:s6_liveInOrder \
  wal_feed_mut_broadcast_before_append:s1_noSilentGap
