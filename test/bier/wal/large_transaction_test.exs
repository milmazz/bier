defmodule Bier.Wal.LargeTransactionTest do
  @moduledoc """
  Issue #185: a transaction that the feed accepts has to reach the subscribers
  that are keeping up.

  The consumer delivers a committed transaction's events in one burst, and a
  subscriber whose mailbox held more than a fixed 1,000 messages was cut loose
  as "too far behind". A single statement touching more than about a thousand
  rows of one table therefore disconnected every subscriber of that table —
  including ones reading as fast as frames were written — although
  `events_max_tx_events` (default 10,000) says a transaction that size is
  deliverable. The mark now follows `events_max_tx_events`.

  The instance below runs at the default settings for both
  `events_max_tx_events` and `events_buffer_size`.
  """
  use ExUnit.Case, async: false

  import Bier.WalTestHelpers

  alias Bier.SSETestClient
  alias Bier.TestPorts

  @moduletag :integration

  @schema "wal_large_tx_test"
  @pub "wal_large_tx_pub"
  @rows 5_000

  setup do
    {:ok, db} =
      Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    Postgrex.query!(db, "CREATE SCHEMA #{@schema}", [])
    Postgrex.query!(db, "CREATE TABLE #{@schema}.events (id int PRIMARY KEY, note text)", [])
    Postgrex.query!(db, "DROP PUBLICATION IF EXISTS #{@pub}", [])
    Postgrex.query!(db, "CREATE PUBLICATION #{@pub} FOR TABLE #{@schema}.events", [])

    on_exit(fn ->
      {:ok, cleanup} =
        Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

      Postgrex.query!(cleanup, "DROP PUBLICATION IF EXISTS #{@pub}", [])
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    end)

    port = TestPorts.free_port()
    name = :"wal_large_tx_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        pool_size: 2,
        db_schemas: [@schema],
        db_channel_enabled: false,
        events_publication: @pub,
        # Only so a stream whose client has gone is noticed promptly at
        # teardown (a closed socket is detected on the next write).
        events_heartbeat_interval: 50,
        router: [port: port, scheme: :http]
      )

    start_supervised!({Bier, opts})
    TestPorts.wait_until_listening(port)
    wait_wal_streaming(db, name)

    conf = Bier.Registry.config(name)
    assert conf.events_max_tx_events == 10_000
    assert conf.events_buffer_size == 1024

    %{db: db, port: port, name: name}
  end

  defp subscribe(ctx, query \\ "") do
    sock = SSETestClient.connect_sse(ctx.port, "/events?table=events" <> query)
    on_exit(fn -> :gen_tcp.close(sock) end)
    SSETestClient.recv_until(sock, ": connected")
    sock
  end

  defp insert_in_one_transaction(db, range) do
    first..last//_ = range

    Postgrex.query!(
      db,
      "INSERT INTO #{@schema}.events SELECT g, 'row-' || g FROM generate_series($1::int, $2::int) g",
      [first, last]
    )
  end

  defp ids(stream), do: ~r/^id: (\S+)$/m |> Regex.scan(stream) |> Enum.map(&List.last/1)

  test "a #{@rows}-row transaction reaches a live subscriber in full, and the stream stays open",
       ctx do
    sock = subscribe(ctx)
    SSETestClient.wait_until(fn -> Bier.Events.Registry.table_subscribers(ctx.name) != [] end)

    insert_in_one_transaction(ctx.db, 1..@rows)

    stream = SSETestClient.recv_until(sock, ~s("note":"row-#{@rows}"), "", 60_000)

    ids = ids(stream)
    assert length(ids) == @rows
    assert ids == Enum.uniq(ids)
    refute stream =~ "bier:reset"

    # Not a parting shot before a disconnect: the subscription carries on.
    insert_in_one_transaction(ctx.db, (@rows + 1)..(@rows + 1))
    assert SSETestClient.recv_until(sock, ~s("note":"row-#{@rows + 1}")) =~ "event: events"
  end

  # What `events_buffer_size` means for a transaction larger than it. Every
  # event of a transaction carries the same commit LSN, so the cursor of its
  # n-th event is `<lsn>.<n>`; the ring keeps the last `events_buffer_size` of
  # them, and a resume from before those is announced, not silently shortened.
  describe "resuming across a transaction larger than the ring (events_buffer_size 1024)" do
    setup ctx do
      sock = subscribe(ctx)
      SSETestClient.wait_until(fn -> Bier.Events.Registry.table_subscribers(ctx.name) != [] end)

      insert_in_one_transaction(ctx.db, 1..@rows)

      [first_id | _] = sock |> SSETestClient.recv_until(~r/^id: \S+\.0@\d+:\d+$/m) |> ids()
      # The cursors below are written by hand as `<lsn>.<n>`, without the
      # timeline a real `id:` ends in: a cursor that names none resumes by
      # position alone (`Bier.Wal.CursorEpochHttpTest`).
      [position, timeline] = String.split(first_id, "@")
      [lsn, "0"] = String.split(position, ".")
      :gen_tcp.close(sock)

      # The whole transaction is in the ring's hands once a later one lands.
      insert_in_one_transaction(ctx.db, (@rows + 1)..(@rows + 1))
      probe = subscribe(ctx, "&last_event_id=#{lsn}.#{@rows - 1}")
      SSETestClient.recv_until(probe, ~s("note":"row-#{@rows + 1}"), "", 30_000)
      :gen_tcp.close(probe)

      %{lsn: lsn, timeline: timeline}
    end

    test "a cursor from the part that was evicted gets history_evicted", ctx do
      sock =
        SSETestClient.connect_sse(ctx.port, "/events?table=events&last_event_id=#{ctx.lsn}.100")

      on_exit(fn -> :gen_tcp.close(sock) end)

      stream = SSETestClient.recv_until(sock, "bier:reset")
      assert SSETestClient.recv_until(sock, "history_evicted", stream) =~ "history_evicted"
    end

    test "a cursor inside the last 1024 events resumes from there", ctx do
      from = @rows - 500

      sock =
        SSETestClient.connect_sse(
          ctx.port,
          "/events?table=events&last_event_id=#{ctx.lsn}.#{from}"
        )

      on_exit(fn -> :gen_tcp.close(sock) end)

      stream = SSETestClient.recv_until(sock, ~s("note":"row-#{@rows + 1}"), "", 30_000)

      refute stream =~ "bier:reset"
      # Events `from + 1 .. @rows - 1` of the big transaction, then the later row.
      assert length(ids(stream)) == @rows - 1 - from + 1
      assert hd(ids(stream)) == "#{ctx.lsn}.#{from + 1}@#{ctx.timeline}"
    end
  end
end
