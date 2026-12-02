defmodule Bier.Events.KeepaliveReuseTest do
  @moduledoc """
  Issue #185: a subscription that the server ends cleanly must leave nothing
  behind in the process that served it.

  On HTTP/1.1 that process is the connection, and a `channel=`-only response
  does not send `Connection: close` — so when a stream ends with `bier:closed`
  (its token expired), Bandit keeps the connection, and the process, for the
  next request. The stream used to rely on "registry entries die with the
  process", which is not what happens here: the entries stayed, the client
  reopened on the same socket as the guide tells it to, and the process
  registered again. Every NOTIFY then arrived twice (n+1 times after n
  expiries), and a later subscription on that connection received events for
  channels it never asked for.
  """
  use ExUnit.Case, async: false

  import Bier.SSETestClient

  alias Bier.TestPorts

  @moduletag :integration

  @secret String.duplicate("k", 32)
  @chat "events_ka_chat"
  @jobs "events_ka_jobs"

  setup do
    port = TestPorts.free_port()
    name = :"events_keepalive_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        router: [port: port, scheme: :http],
        pool_size: 2,
        jwt_secret: @secret,
        db_anon_role: "postgrest_test_anonymous",
        events_channels: [@chat, @jobs],
        events_heartbeat_interval: 50
      )

    start_supervised!({Bier, opts})
    TestPorts.wait_until_listening(port)
    wait_until_listener_connected(name)

    %{port: port, name: name}
  end

  # Accepted now (inside the 30s skew allowance), expired within two seconds.
  defp expiring_token, do: sign_hs256(%{"exp" => System.system_time(:second) - 28}, @secret)
  defp lasting_token, do: sign_hs256(%{"exp" => System.system_time(:second) + 3600}, @secret)

  defp request(sock, channel, token) do
    :ok =
      :gen_tcp.send(
        sock,
        "GET /events?channel=#{channel}&access_token=#{token} HTTP/1.1\r\n" <>
          "host: 127.0.0.1\r\naccept: text/event-stream\r\n\r\n"
      )
  end

  # Open a subscription to `channel` and read it to its clean end: the terminal
  # `bier:closed` frame, then the chunked body's last chunk. The socket is
  # still open afterwards — that is the point.
  defp subscribe_until_token_expires(port, name, channel) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)
    on_exit(fn -> :gen_tcp.close(sock) end)

    request(sock, channel, expiring_token())
    head = recv_until(sock, ": connected")
    assert head =~ "HTTP/1.1 200"
    refute head =~ ~r/connection: close/i

    wait_until(fn -> Bier.Events.Registry.subscriber_count(name, channel) == 1 end)

    ended = recv_until(sock, "0\r\n\r\n")
    assert ended =~ "event: bier:closed"
    assert ended =~ ~s({"reason":"token_expired"})

    sock
  end

  test "ending a stream removes its registry entries, while the connection lives", ctx do
    sock = subscribe_until_token_expires(ctx.port, ctx.name, @chat)

    assert Bier.Events.Registry.subscriber_count(ctx.name, @chat) == 0

    # The connection really was kept: it answers another request.
    request(sock, @chat, lasting_token())
    assert recv_until(sock, ": connected") =~ "HTTP/1.1 200"
  end

  test "a subscription reopened on the same connection gets each event once", ctx do
    sock = subscribe_until_token_expires(ctx.port, ctx.name, @chat)

    request(sock, @chat, lasting_token())
    recv_until(sock, ": connected")
    wait_until(fn -> Bier.Events.Registry.subscriber_count(ctx.name, @chat) >= 1 end)

    notify(ctx.name, @chat, "first")
    notify(ctx.name, @chat, "second")

    stream = recv_until(sock, "data: second")

    assert length(String.split(stream, "data: first")) - 1 == 1,
           "the first event was delivered more than once: #{inspect(stream)}"

    assert Bier.Events.Registry.subscriber_count(ctx.name, @chat) == 1
  end

  test "a later subscription on that connection gets only its own channels", ctx do
    sock = subscribe_until_token_expires(ctx.port, ctx.name, @chat)

    request(sock, @jobs, lasting_token())
    recv_until(sock, ": connected")
    wait_until(fn -> Bier.Events.Registry.subscriber_count(ctx.name, @jobs) == 1 end)

    notify(ctx.name, @chat, "not-for-this-subscriber")
    notify(ctx.name, @jobs, "mine")

    stream = recv_until(sock, "data: mine")

    refute stream =~ "not-for-this-subscriber"
    refute stream =~ "event: #{@chat}"
  end
end
