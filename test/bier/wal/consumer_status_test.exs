defmodule Bier.Wal.ConsumerStatusTest do
  @moduledoc """
  Issue #185: the consumer told PostgreSQL how far it had got only when
  PostgreSQL asked — a standby status update went out for a keepalive whose
  "reply requested" flag was set, and for no other. The server sets that flag
  from `wal_sender_timeout`, so how often the slot's position advanced, and
  with it how much WAL the server had to keep, was that setting's decision;
  with the timeout disabled the flag is never set at all.

  Every keepalive is answered now. Callback-level, like
  `Bier.Wal.ConsumerSlotRetryTest`; `Bier.Wal.StandbyStatusTest` checks the
  effect on a live slot.
  """
  use ExUnit.Case, async: true

  alias Bier.Wal.Consumer

  setup do
    name = :"wal_status_#{System.unique_integer([:positive])}"
    conf = struct!(Bier.Config, name: name, events_publication: "irrelevant")
    {:ok, state} = Consumer.init(conf)
    %{state: state}
  end

  defp keepalive(wal_end, reply_requested),
    do: <<?k, wal_end::64, 0::64, reply_requested>>

  # written, flushed, applied, client clock, reply requested
  defp decode(<<?r, written::64, flushed::64, applied::64, _clock::64, reply>>),
    do: %{written: written, flushed: flushed, applied: applied, reply_requested: reply}

  test "a keepalive is answered when the server asks, as before", %{state: state} do
    assert {:noreply, [status], _state} = Consumer.handle_data(keepalive(1_000, 1), state)

    assert %{written: 1_001, flushed: 1_001, applied: 1_001} = decode(status)
  end

  test "a keepalive is answered when the server does not ask", %{state: state} do
    assert {:noreply, [status], _state} = Consumer.handle_data(keepalive(1_000, 0), state)

    assert %{written: 1_001, flushed: 1_001, applied: 1_001} = decode(status)
  end

  # Or the two sides would answer each other without end.
  test "the answer never asks for a reply itself", %{state: state} do
    for reply_requested <- [0, 1] do
      {:noreply, [status], _state} =
        Consumer.handle_data(keepalive(1_000, reply_requested), state)

      assert decode(status).reply_requested == 0
    end
  end

  # Between Begin and Commit the server's end of WAL is ahead of what has been
  # delivered; only the last completed transaction may be confirmed.
  test "inside a transaction the answer confirms no more than was delivered", %{state: state} do
    tx = %{events: [], count: 0, bytes: 0, overflow: false, tables: MapSet.new()}
    in_tx = %{state | tx: tx, confirmed: 400}

    for reply_requested <- [0, 1] do
      assert {:noreply, [status], _state} =
               Consumer.handle_data(keepalive(1_000, reply_requested), in_tx)

      assert %{written: 400, flushed: 400, applied: 400} = decode(status)
    end
  end
end
