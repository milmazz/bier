defmodule Bier.Wal.StreamFailureBackoffTest do
  @moduledoc """
  Issue #185, on a live server: a replication stream that keeps failing after
  its slot was created.

  Dropping the publication while the feed runs does it. pgoutput looks the
  publication up when it decodes a change, so from then on every write kills
  the current stream (`publication "…" does not exist`); the consumer
  reconnected at once, created a new slot at once, and told every table
  subscriber `stream_restarted` — once per write, for as long as writes kept
  coming. The restarts are now spaced out on the consumer's backoff, and the
  feed still comes back by itself when the publication does.

  `Bier.Wal.ConsumerStreamRetryTest` pins the mechanism without a database.
  """
  use ExUnit.Case, async: false

  import Bier.WalTestHelpers

  alias Bier.TestPorts

  @moduletag :integration

  @schema "wal_stream_backoff_test"
  @pub "wal_stream_backoff_pub"

  setup do
    {:ok, db} =
      Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    Postgrex.query!(db, "CREATE SCHEMA #{@schema}", [])
    Postgrex.query!(db, "CREATE TABLE #{@schema}.orders (id serial PRIMARY KEY, note text)", [])
    Postgrex.query!(db, "DROP PUBLICATION IF EXISTS #{@pub}", [])
    Postgrex.query!(db, "CREATE PUBLICATION #{@pub} FOR TABLE #{@schema}.orders", [])

    on_exit(fn ->
      {:ok, cleanup} =
        Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

      Postgrex.query!(cleanup, "DROP PUBLICATION IF EXISTS #{@pub}", [])
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    end)

    name = :"wal_stream_backoff_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        pool_size: 2,
        db_schemas: [@schema],
        db_channel_enabled: false,
        events_publication: @pub,
        router: [port: TestPorts.free_port(), scheme: :http]
      )

    start_supervised!({Bier, opts})
    wait_wal_streaming(db, name)

    %{db: db, name: name}
  end

  defp insert(db, note),
    do: Postgrex.query!(db, "INSERT INTO #{@schema}.orders (note) VALUES ($1)", [note])

  defp resets_within(ms, count \\ 0) do
    started = System.monotonic_time(:millisecond)

    receive do
      {:bier_wal_reset, "stream_restarted"} ->
        resets_within(max(ms - (System.monotonic_time(:millisecond) - started), 0), count + 1)
    after
      ms -> count
    end
  end

  # The server this run is against, asked once while the module compiles (as
  # `Bier.Wal.AuthorizeLockFreeTest` does). The stream is killed here by
  # dropping its publication, and from PostgreSQL 18 on a missing publication
  # no longer ends the stream, so there is nothing to restart: the test must
  # show as SKIPPED there, not pass having asserted nothing. The restart
  # delay itself is covered on every version by `ConsumerStreamRetryTest`.
  {:ok, probe} =
    Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

  %{rows: [[server_version_num]]} =
    Postgrex.query!(probe, "SELECT current_setting('server_version_num')::int", [])

  GenServer.stop(probe)

  @kills_the_stream if server_version_num >= 180_000,
                      do: "a dropped publication does not end the stream on PostgreSQL 18+",
                      else: false

  @tag capture_log: true
  @tag skip: @kills_the_stream
  test "a stream that every write kills is not restarted once per write", %{db: db, name: name} do
    table = {@schema, "orders"}
    :ok = Bier.Events.Registry.register_table(name, table, nil)

    # The feed works.
    insert(db, "before")
    assert_receive {:bier_wal_event, ^table, _cursor, %{kind: :insert}}, 5_000

    Postgrex.query!(db, "DROP PUBLICATION #{@pub}", [])

    # The first write after the drop kills a stream that had been healthy:
    # that one is restarted immediately, as any dropped connection is.
    insert(db, "kills the healthy stream")
    assert_receive {:bier_wal_reset, "stream_restarted"}, 5_000

    # Now a second of writes, one every 50ms. Each kills whatever stream is
    # running. Undamped that is a restart, and a reset for every subscriber,
    # per write; damped, the first of these failures waits 500ms and the next
    # about a second.
    writer =
      Task.async(fn ->
        for n <- 1..20 do
          insert(db, "write #{n}")
          Process.sleep(50)
        end
      end)

    resets = resets_within(1_000)
    Task.await(writer, 10_000)

    assert resets <= 3, "#{resets} stream restarts were announced in one second"

    # And it heals without a restart of the instance: once the publication is
    # back, the next attempt streams again.
    Postgrex.query!(db, "CREATE PUBLICATION #{@pub} FOR TABLE #{@schema}.orders", [])
    wait_until_delivered(db, table)
  end

  # The retry is on a backoff that has been growing, so keep writing until a
  # row comes through rather than guessing when the stream is back.
  defp wait_until_delivered(db, table, attempts \\ 60) do
    insert(db, "after")

    receive do
      {:bier_wal_event, ^table, _cursor, %{kind: :insert, row: %{"note" => "after"}}} -> :ok
    after
      500 ->
        if attempts > 0,
          do: wait_until_delivered(db, table, attempts - 1),
          else: flunk("the feed did not recover after the publication was recreated")
    end
  end
end
