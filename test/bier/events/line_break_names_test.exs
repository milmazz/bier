defmodule Bier.Events.LineBreakNamesTest do
  @moduledoc """
  Issue #185: the `event:` field of a frame is the channel or table name,
  written as it is. A line break is a field separator to an SSE parser, so a
  name holding one adds fields of its own to every frame: a channel named
  `"chat\\nevent: bier:closed"` reads, on the client, as the stream's own
  control event with an application-controlled payload behind it.

  Both names are the operator's (the `events_channels` allowlist, a table in
  the database), so this is a guard and not a defence: a channel like that is
  refused at boot, a table like that is not subscribable.
  """
  use ExUnit.Case, async: false

  import Bier.WalTestHelpers

  alias Bier.SSETestClient
  alias Bier.TestPorts

  @moduletag :integration

  describe "events_channels" do
    for {label, name} <- [
          {"a line feed", "chat\nevent: bier:closed"},
          {"a carriage return", "chat\revent: bier:closed"}
        ] do
      test "an entry holding #{label} is refused" do
        assert {:error, message} = Bier.Config.validate_events_channels([unquote(name)])
        assert message =~ "line break"
      end
    end

    test "the frame such a name would have produced carries a second event field" do
      frame = IO.iodata_to_binary(Bier.Events.SSE.frame("chat\nevent: bier:closed", "x"))

      assert frame == "event: chat\nevent: bier:closed\ndata: x\n\n"
    end
  end

  describe "table=" do
    @schema "events_linebreak_test"
    @pub "events_linebreak_pub"
    @table "orders\nevent: bier:closed"

    setup do
      {:ok, db} =
        Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

      Postgrex.query!(db, "DROP PUBLICATION IF EXISTS #{@pub}", [])
      Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      Postgrex.query!(db, "CREATE SCHEMA #{@schema}", [])
      Postgrex.query!(db, ~s|CREATE TABLE #{@schema}."#{@table}" (id serial PRIMARY KEY)|, [])
      Postgrex.query!(db, ~s|CREATE PUBLICATION #{@pub} FOR TABLE #{@schema}."#{@table}"|, [])

      on_exit(fn ->
        {:ok, cleanup} =
          Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

        Postgrex.query!(cleanup, "DROP PUBLICATION IF EXISTS #{@pub}", [])
        Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
        GenServer.stop(cleanup)
      end)

      name = :"events_linebreak_#{System.unique_integer([:positive])}"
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

      %{port: port}
    end

    test "a published table whose name holds a line break is not subscribable", %{port: port} do
      sock = SSETestClient.connect_sse(port, "/events?table=" <> URI.encode_www_form(@table))
      response = SSETestClient.recv_until(sock, ~r/\}$|: connected/)
      :gen_tcp.close(sock)

      assert response =~ "HTTP/1.1 404"
      assert response =~ "BIER003"
    end
  end
end
