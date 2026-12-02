defmodule Bier.Wal.EventsHookRoleTest do
  @moduledoc """
  A `table=` subscription is authorized as the role the request ends up with,
  which is the role `db-pre-request` leaves — not the one the token names.

  The hook may switch roles (`SET LOCAL ROLE`), and every read then runs as the
  role it chose. The events endpoint ran the hook and threw its result away: it
  went on to check the table's privileges for the token's role, and remembered
  that role for every later recheck. So a request the hook had downgraded was
  refused `GET /orders` and handed the same table's row images as a stream.
  """
  use ExUnit.Case, async: false

  import Bier.WalTestHelpers

  alias Bier.SSETestClient
  alias Bier.TestPorts

  @moduletag :integration

  @schema "wal_hook_role_test"
  @pub "wal_hook_role_pub"
  @secret "reallyreallyreallyreallyverysafe"

  # May read `orders`.
  @reader "postgrest_test_author"
  # May not.
  @stranger "postgrest_test_default_role"

  setup do
    {:ok, db} =
      Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

    for sql <- [
          "DROP PUBLICATION IF EXISTS #{@pub}",
          "DROP SCHEMA IF EXISTS #{@schema} CASCADE",
          "CREATE SCHEMA #{@schema}",
          "CREATE TABLE #{@schema}.orders (id serial PRIMARY KEY, note text)",
          "CREATE PUBLICATION #{@pub} FOR TABLE #{@schema}.orders",
          "GRANT USAGE ON SCHEMA #{@schema} TO #{@reader}, #{@stranger}",
          "GRANT SELECT ON #{@schema}.orders TO #{@reader}"
        ] do
      Postgrex.query!(db, sql, [])
    end

    on_exit(fn ->
      {:ok, cleanup} =
        Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

      Postgrex.query!(cleanup, "DROP PUBLICATION IF EXISTS #{@pub}", [])
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    end)

    port = TestPorts.free_port()
    name = :"wal_hook_role_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        pool_size: 2,
        db_schemas: [@schema],
        db_channel_enabled: false,
        events_publication: @pub,
        events_heartbeat_interval: 50,
        db_anon_role: "postgrest_test_anonymous",
        jwt_secret: @secret,
        # Switches on the token's `id`: 1 to the reader, 2 to the stranger.
        db_pre_request: "test.switch_role",
        router: [port: port, scheme: :http]
      )

    start_supervised!({Bier, opts})
    TestPorts.wait_until_listening(port)
    wait_wal_streaming(db, name)

    %{port: port}
  end

  defp token(claims), do: SSETestClient.sign_hs256(claims, @secret)

  defp read_status(port, token) do
    Req.get!("http://127.0.0.1:#{port}/orders",
      headers: [{"authorization", "Bearer " <> token}],
      retry: false
    ).status
  end

  # The endpoint answers with an error document or a stream that never ends,
  # so it is read off a raw socket: to the end of the error's JSON body, or to
  # the stream's opening comment.
  defp subscribe(port, token) do
    sock = SSETestClient.connect_sse(port, "/events?table=orders&access_token=" <> token)
    on_exit(fn -> :gen_tcp.close(sock) end)

    text = SSETestClient.recv_until(sock, ~r/\}$|: connected/)
    [_, status] = Regex.run(~r{^HTTP/1\.1 (\d+)}, text)

    %{status: String.to_integer(status), text: text}
  end

  test "a role the hook downgrades is refused the stream, as it is the read", %{port: port} do
    token = token(%{"role" => @reader, "id" => 2})

    assert read_status(port, token) == 403

    events = subscribe(port, token)

    assert events.status == 404, events.text
    assert events.text =~ ~s("code":"BIER003")
    refute events.text =~ "text/event-stream"
  end

  test "a role the hook upgrades gets the stream, as it gets the read", %{port: port} do
    token = token(%{"role" => @stranger, "id" => 1})

    assert read_status(port, token) == 200

    events = subscribe(port, token)

    assert events.status == 200, events.text
    assert events.text =~ "text/event-stream"
  end

  test "a role the hook leaves alone is still judged as itself", %{port: port} do
    assert subscribe(port, token(%{"role" => @reader})).status == 200
    assert subscribe(port, token(%{"role" => @stranger})).status == 404
  end
end
