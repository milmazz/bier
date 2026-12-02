defmodule Bier.Wal.ConsumerEpochTest do
  @moduledoc """
  Issue #185, the consumer's side: every (re)connect asks the server which
  timeline it is on (`IDENTIFY_SYSTEM`, on the replication connection itself,
  so the answer is about the server the stream comes from) and starts the
  Buffer's new generation on it. Callback-level, like
  `Bier.Wal.ConsumerSlotRetryTest`.
  """
  use ExUnit.Case, async: true

  alias Bier.Wal.Buffer
  alias Bier.Wal.Consumer

  setup do
    name = :"wal_epoch_#{System.unique_integer([:positive])}"
    conf = struct!(Bier.Config, name: name, events_publication: "irrelevant")
    start_supervised!({Buffer, conf})
    {:ok, state} = Consumer.init(conf)
    %{name: name, state: state}
  end

  # What postgrex hands back for IDENTIFY_SYSTEM: one row, values as text.
  defp identified(timeline) do
    [
      %Postgrex.Result{
        columns: ["systemid", "timeline", "xlogpos", "dbname"],
        rows: [["7412345678901234567", timeline, "0/1A2B3C40", "bier_test"]],
        num_rows: 1
      }
    ]
  end

  test "a connect asks for the timeline before anything else", %{state: state} do
    assert {:query, "IDENTIFY_SYSTEM", _state} = Consumer.handle_connect(state)
  end

  test "the slot is created once the timeline is known", %{state: state} do
    {:query, _sql, connected} = Consumer.handle_connect(state)

    assert {:query, sql, identified} = Consumer.handle_result(identified("3"), connected)
    assert sql =~ "CREATE_REPLICATION_SLOT"
    assert identified.epoch == {7_412_345_678_901_234_567, 3}
  end

  test "the new generation is started on that timeline", %{name: name, state: state} do
    {:query, _sql, connected} = Consumer.handle_connect(state)
    {:query, _sql, identified} = Consumer.handle_result(identified("3"), connected)

    assert {:stream, _sql, [], _state} = Consumer.handle_result([%Postgrex.Result{}], identified)
    assert Buffer.epoch(name) == {7_412_345_678_901_234_567, 3}
  end

  test "a reconnect forgets the previous connection's timeline", %{state: state} do
    {:query, _sql, connected} = Consumer.handle_connect(state)
    {:query, _sql, identified} = Consumer.handle_result(identified("3"), connected)
    {:noreply, disconnected} = Consumer.handle_disconnect(identified)

    assert {:query, "IDENTIFY_SYSTEM", reconnected} = Consumer.handle_connect(disconnected)
    assert reconnected.epoch == nil
  end

  test "an answer that names no usable timeline leaves it unknown", %{name: name, state: state} do
    {:query, _sql, connected} = Consumer.handle_connect(state)

    assert {:query, sql, unknown} = Consumer.handle_result(identified("not-a-number"), connected)
    assert sql =~ "CREATE_REPLICATION_SLOT"
    assert unknown.epoch == nil

    assert {:stream, _sql, [], _state} = Consumer.handle_result([%Postgrex.Result{}], unknown)
    assert Buffer.epoch(name) == nil
  end
end
