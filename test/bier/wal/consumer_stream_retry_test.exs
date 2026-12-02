defmodule Bier.Wal.ConsumerStreamRetryTest do
  @moduledoc """
  Issue #185: a replication stream that fails right after it started must not
  be restarted at full speed.

  A stream error makes `Postgrex.ReplicationConnection` reconnect at once (its
  own backoff only covers a failing `connect`), and `handle_connect/1` created
  a new slot at once. Every cycle creates a slot, bumps the Buffer generation
  and pushes `stream_restarted` at every table subscriber — who each answer,
  as the guide tells them to, with a fresh bootstrapping `GET`. Observed
  against PostgreSQL 17 with a publication the stream could not start on: 37
  cycles a second. (`Bier.Wal.StreamFailureBackoffTest` shows the same loop
  on a live server; this file pins the mechanism through the callbacks.)

  The slot-creation backoff that already existed now also spaces out restarts
  of a stream that did not last.
  """
  use ExUnit.Case, async: true

  alias Bier.Wal.Consumer

  setup do
    name = :"wal_stream_retry_#{System.unique_integer([:positive])}"
    conf = struct!(Bier.Config, name: name, events_publication: "irrelevant")
    # A successful slot creation bumps the Buffer's generation.
    start_supervised!({Bier.Wal.Buffer, conf})
    {:ok, state} = Consumer.init(conf)
    %{name: name, state: state}
  end

  # A connect asks the server for its timeline first (`IDENTIFY_SYSTEM`, see
  # `Bier.Wal.ConsumerEpochTest`); what this file is about is what follows the
  # answer: the slot, or the delay before it.
  defp connect(state) do
    {:query, "IDENTIFY_SYSTEM", asked} = Consumer.handle_connect(state)

    Consumer.handle_result(
      [
        %Postgrex.Result{
          columns: ["systemid", "timeline", "xlogpos", "dbname"],
          rows: [["7412345678901234567", "1", "0/0", "bier_test"]]
        }
      ],
      asked
    )
  end

  # connect -> slot created -> START_REPLICATION issued.
  defp start_stream(state) do
    {:query, _sql, connected} = connect(state)
    start_stream_on_slot(connected)
  end

  defp start_stream_on_slot(state) do
    assert {:stream, sql, [], streaming} = Consumer.handle_result([%Postgrex.Result{}], state)
    assert sql =~ "START_REPLICATION"
    streaming
  end

  # The stream errors: postgrex calls handle_disconnect/1, reconnects
  # immediately, and calls handle_connect/1.
  defp fail_stream(state) do
    {:noreply, disconnected} = Consumer.handle_disconnect(state)
    connect(disconnected)
  end

  # As if the stream had been running for `ms` when it failed.
  defp aged(state, ms), do: %{state | stream_started_at: state.stream_started_at - ms}

  test "the first connect creates its slot at once", %{state: state} do
    assert {:query, sql, _state} = connect(state)
    assert sql =~ "CREATE_REPLICATION_SLOT"
  end

  test "a stream that ended right after it started is restarted after a delay", %{state: state} do
    streaming = start_stream(state)

    assert {:noreply, waiting} = fail_stream(streaming)
    refute_received :bier_wal_retry_slot

    assert_receive :bier_wal_retry_slot, 2_000
    assert {:query, sql, _state} = Consumer.handle_info(:bier_wal_retry_slot, waiting)
    assert sql =~ "CREATE_REPLICATION_SLOT"
  end

  test "the delay grows for as long as streams keep failing", %{state: state} do
    {:noreply, first} = state |> start_stream() |> fail_stream()
    {:query, _sql, retried} = Consumer.handle_info(:bier_wal_retry_slot, first)
    {:noreply, second} = retried |> start_stream_on_slot() |> fail_stream()
    {:query, _sql, retried} = Consumer.handle_info(:bier_wal_retry_slot, second)
    {:noreply, third} = retried |> start_stream_on_slot() |> fail_stream()

    assert first.stream_backoff == 500
    assert second.stream_backoff > first.stream_backoff
    assert third.stream_backoff > second.stream_backoff
    assert third.stream_backoff <= 2_000
  end

  test "a stream that lasted is restarted at once, and ends the escalation", %{state: state} do
    {:noreply, waiting} = state |> start_stream() |> fail_stream()
    assert waiting.stream_backoff == 500
    {:query, _sql, retried} = Consumer.handle_info(:bier_wal_retry_slot, waiting)

    lasting = retried |> start_stream_on_slot() |> aged(60_000)

    assert {:query, sql, restarted} = fail_stream(lasting)
    assert sql =~ "CREATE_REPLICATION_SLOT"
    assert restarted.stream_backoff == nil
  end

  test "a connection lost before any stream started is not held back", %{state: state} do
    {:query, _sql, connected} = connect(state)

    assert {:query, _sql, _state} = fail_stream(connected)
  end

  test "every stream that does start is announced exactly once", %{name: name, state: state} do
    :ok = Bier.Events.Registry.register_table(name, {"api", "orders"}, nil)

    {:noreply, waiting} = state |> start_stream() |> fail_stream()
    assert_received {:bier_wal_reset, "stream_restarted"}
    refute_received {:bier_wal_reset, _reason}

    # Waiting out the delay announces nothing: no slot, no new history epoch.
    {:query, _sql, retried} = Consumer.handle_info(:bier_wal_retry_slot, waiting)
    refute_received {:bier_wal_reset, _reason}

    start_stream_on_slot(retried)
    assert_received {:bier_wal_reset, "stream_restarted"}
    refute_received {:bier_wal_reset, _reason}
  end

  test "a disconnect while waiting cancels the pending retry", %{state: state} do
    {:noreply, waiting} = state |> start_stream() |> fail_stream()

    # The connection drops again before the delayed slot creation fires; the
    # reconnect schedules its own. Only one retry may be outstanding, or the
    # second would try to create a slot on a connection that is streaming.
    {:noreply, again} = fail_stream(waiting)

    assert_receive :bier_wal_retry_slot, 2_000
    refute_receive :bier_wal_retry_slot, 700
    assert again.stream_backoff == waiting.stream_backoff
  end
end
