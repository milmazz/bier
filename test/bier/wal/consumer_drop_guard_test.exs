defmodule Bier.Wal.ConsumerDropGuardTest do
  @moduledoc """
  Issue #185: when a transaction exceeds the cap, the consumer drops the
  affected tables' history from the Buffer and tells their subscribers
  `transaction_too_large`. Buffering a normal transaction already survives a
  Buffer that cannot answer (`retain/2`: a timeout, or the Buffer dying in the
  instant before the supervisor restarts both); the drop did not, so the same
  moment crashed the consumer on its own account before anyone was told
  anything.

  Callback-level, like `Bier.Wal.ConsumerSlotRetryTest`: no Buffer is running
  for this instance name, which is exactly the "cannot answer" case.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Bier.Wal.Consumer

  @orders {"api", "orders"}

  # A pgoutput Commit inside an XLogData frame.
  defp commit(lsn),
    do: <<?w, 0::64, 0::64, 0::64, ?C, 0, lsn::64, lsn + 8::64, 0::64>>

  test "an oversized transaction is announced even when the Buffer cannot answer" do
    name = :"wal_drop_guard_#{System.unique_integer([:positive])}"
    conf = struct!(Bier.Config, name: name, events_publication: "irrelevant")
    {:ok, state} = Consumer.init(conf)

    :ok = Bier.Events.Registry.register_table(name, @orders, nil)

    overflowed = %{
      state
      | tx: %{events: [], count: 0, bytes: 0, overflow: true, tables: MapSet.new([@orders])}
    }

    log =
      capture_log(fn ->
        assert {:noreply, after_commit} = Consumer.handle_data(commit(1_000), overflowed)
        assert after_commit.tx == nil
      end)

    assert_received {:bier_wal_reset, "transaction_too_large"}
    assert log =~ "buffer unavailable"
  end
end
