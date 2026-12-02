defmodule Bier.Wal.CursorEpochHttpTest do
  @moduledoc """
  Issue #185, end to end: the `id:` of a table event names the timeline the
  server reported, and a resume is checked against it.

  A real timeline change needs a failover, which one test server cannot stage,
  so the "other timeline" here is a cursor edited to name one. What is real:
  the timeline in the `id:` is the one PostgreSQL reports, a cursor carrying it
  resumes, a cursor naming another one is answered with `bier:reset`, and a
  cursor in the form issued up to v0.4.0 — no timeline — resumes as before.
  """
  use ExUnit.Case, async: false

  import Bier.WalTestHelpers

  alias Bier.SSETestClient
  alias Bier.TestPorts

  @moduletag :integration

  @schema "wal_cursor_epoch_test"
  @pub "wal_cursor_epoch_pub"

  defp superuser_opts, do: Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1)

  setup do
    {:ok, db} = Postgrex.start_link(superuser_opts())

    Postgrex.query!(db, "DROP PUBLICATION IF EXISTS #{@pub}", [])
    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    Postgrex.query!(db, "CREATE SCHEMA #{@schema}", [])
    Postgrex.query!(db, "CREATE TABLE #{@schema}.orders (id serial PRIMARY KEY, note text)", [])
    Postgrex.query!(db, "CREATE PUBLICATION #{@pub} FOR TABLE #{@schema}.orders", [])

    on_exit(fn ->
      {:ok, cleanup} = Postgrex.start_link(superuser_opts())
      Postgrex.query!(cleanup, "DROP PUBLICATION IF EXISTS #{@pub}", [])
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    name = :"wal_cursor_epoch_#{System.unique_integer([:positive])}"
    port = TestPorts.free_port()

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        pool_size: 2,
        db_schemas: [@schema],
        db_channel_enabled: false,
        events_publication: @pub,
        events_heartbeat_interval: 50,
        router: [port: port, scheme: :http]
      )

    start_supervised!({Bier, opts})
    wait_wal_streaming(db, name)

    # One event to take a cursor from, and one after it to resume to.
    sock = SSETestClient.connect_sse(port, "/events?table=orders")
    SSETestClient.recv_until(sock, ~r/: connected/)
    insert(db, "first")
    raw = SSETestClient.recv_until(sock, ~r/"note":"first"/)
    insert(db, "second")
    SSETestClient.recv_until(sock, ~r/"note":"second"/)
    :gen_tcp.close(sock)

    [_all, id] = Regex.run(~r/id: ([^\n]+)\n/, raw)

    %{db: db, port: port, id: id}
  end

  defp insert(db, note),
    do: Postgrex.query!(db, "INSERT INTO #{@schema}.orders (note) VALUES ($1)", [note])

  defp resume(port, cursor, until) do
    path = "/events?table=orders&last_event_id=" <> URI.encode_www_form(cursor)
    sock = SSETestClient.connect_sse(port, path)
    raw = SSETestClient.recv_until(sock, until)
    :gen_tcp.close(sock)
    raw
  end

  test "an event's id names the cluster and the timeline the server is on", %{db: db, id: id} do
    %{rows: [[system_id, timeline]]} =
      Postgrex.query!(
        db,
        "SELECT (SELECT system_identifier::text FROM pg_control_system()), " <>
          "(SELECT timeline_id FROM pg_control_checkpoint())",
        []
      )

    assert [_all, cluster, issued_on] = Regex.run(~r|^[0-9A-F]+/[0-9A-F]+\.0@(\d+):(\d+)$|, id)
    assert cluster == system_id
    assert String.to_integer(issued_on) == timeline
  end

  test "a cursor from the current timeline resumes", %{port: port, id: id} do
    raw = resume(port, id, ~r/"note":"second"/)

    refute raw =~ "bier:reset"
    refute raw =~ ~s("note":"first")
  end

  test "a cursor from another timeline is answered with a reset", %{port: port, id: id} do
    [position, epoch] = String.split(id, "@")
    [cluster, timeline] = String.split(epoch, ":")
    elsewhere = "#{position}@#{cluster}:#{String.to_integer(timeline) + 1}"

    raw = resume(port, elsewhere, ~r/bier:reset\ndata: [^\n]+\n/)

    assert raw =~ ~s(event: bier:reset\ndata: {"reason":"stream_restarted"})
    refute raw =~ ~s("note":"second")
  end

  test "a cursor from another cluster on the same timeline is answered with a reset too",
       %{port: port, id: id} do
    # What a cutover to a different cluster looks like: every cluster starts
    # at timeline 1, so only the system identifier tells them apart.
    [position, epoch] = String.split(id, "@")
    [cluster, timeline] = String.split(epoch, ":")
    elsewhere = "#{position}@#{String.to_integer(cluster) + 1}:#{timeline}"

    raw = resume(port, elsewhere, ~r/bier:reset\ndata: [^\n]+\n/)

    assert raw =~ ~s(event: bier:reset\ndata: {"reason":"stream_restarted"})
    refute raw =~ ~s("note":"second")
  end

  test "a cursor in the form issued up to v0.4.0 resumes as before", %{port: port, id: id} do
    [position, _timeline] = String.split(id, "@")

    raw = resume(port, position, ~r/"note":"second"/)

    refute raw =~ "bier:reset"
    refute raw =~ ~s("note":"first")
  end
end
