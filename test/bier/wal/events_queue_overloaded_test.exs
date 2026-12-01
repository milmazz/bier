defmodule Bier.EventsQueueOverloadedTest do
  @moduledoc """
  Pure, process-local test for `Bier.Events.queue_overloaded?/1` — the
  slow-subscriber guard checked in the `{:bier_wal_event, ...}` clause of
  `Bier.Events`'s streaming loop — and for `Bier.Events.high_water_mark/1`,
  which decides the mark it is checked against.

  Unlike the sibling `events_http_test.exs` in this directory, this needs no
  DB connection, publication, or running `Bier` instance: the guard reads
  only `self()`'s own mailbox length, so a real slow socket would be far
  less deterministic than just flooding this test process directly. Kept as
  its own file (rather than folded into `events_http_test.exs`) so it can
  run async and skip that file's per-test instance boot.
  """
  use ExUnit.Case, async: true

  # Pinned at the boundary rather than comfortably past it: flooding well
  # past the mark and asserting the guard trips would hold on ANY threshold
  # at or below the flood size, so it could not tell `>` from `>=` and would
  # survive the mark being moved. A mark of 1_000 means 1_000 queued messages
  # must NOT trip it and 1_001 must.
  @mark 1_000

  test "queue_overloaded? is false at the high-water mark and true one past it" do
    refute Bier.Events.queue_overloaded?(@mark)

    for n <- 1..@mark, do: send(self(), {:flood, n})
    refute Bier.Events.queue_overloaded?(@mark)

    send(self(), {:flood, @mark + 1})
    assert Bier.Events.queue_overloaded?(@mark)

    for _ <- 1..(@mark + 1), do: receive(do: ({:flood, _} -> :ok))
    refute Bier.Events.queue_overloaded?(@mark)
  end

  # #185: the consumer hands a subscriber a whole committed transaction at
  # once, so a caught-up subscriber's mailbox legitimately holds up to
  # `events_max_tx_events` messages. A mark below that (it was a fixed 1_000
  # against a default cap of 10_000) cut every subscriber loose on a
  # transaction the feed itself accepts.
  describe "high_water_mark/1" do
    defp config(opts), do: Bier.Config.new!(opts, Bier.schema())

    test "leaves room for the largest transaction the feed delivers, at the defaults" do
      conf = config([])

      assert conf.events_max_tx_events == 10_000
      assert Bier.Events.high_water_mark(conf) > conf.events_max_tx_events
    end

    test "follows events_max_tx_events, with the same headroom above it" do
      headroom = Bier.Events.high_water_mark(config([])) - 10_000

      assert headroom >= 1_000

      for max <- [1, 5, 50_000] do
        assert Bier.Events.high_water_mark(config(events_max_tx_events: max)) == max + headroom
      end
    end
  end
end
