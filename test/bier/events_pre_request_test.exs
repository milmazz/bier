defmodule Bier.EventsPreRequestTest do
  @moduledoc """
  `db-pre-request` gates the events endpoint like every other endpoint.

  A subscription is a long-lived read, and the realtime guide says it is
  authenticated exactly like an API request. The hook is part of that: it is
  where an operator checks an API key, refuses a revoked token or downgrades a
  role, and PostgREST documents it as the place for such checks. The events
  endpoint verified the JWT and stopped there — it never opened the request's
  transaction — so a request the hook refuses everywhere else was handed a
  stream.

  The hook runs once, when the subscription is requested, inside the same auth
  context (role, `request.*` GUCs) an API request gets.
  """
  use ExUnit.Case, async: false

  alias Bier.SSETestClient
  alias Bier.TestPorts

  @moduletag :integration

  @secret "reallyreallyreallyreallyverysafe"

  setup_all do
    port = TestPorts.free_port()
    name = :"events_pre_request_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.auth_opts()
      |> Keyword.merge(
        name: name,
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: ["test"],
        # Raises `Disabled ID --> 3` for a token whose `id` claim is 3.
        db_pre_request: "test.switch_role",
        events_channels: ["orders"]
      )

    {:ok, pid} = Bier.start_link(opts)
    on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    TestPorts.wait_until_listening(port)
    %{port: port}
  end

  defp jwt(claims) do
    {_meta, token} =
      @secret
      |> JOSE.JWK.from_oct()
      |> JOSE.JWT.sign(%{"alg" => "HS256"}, claims)
      |> JOSE.JWS.compact()

    token
  end

  defp subscribe(port, query) do
    sock = SSETestClient.connect_sse(port, "/events?channel=orders" <> query)
    on_exit(fn -> :gen_tcp.close(sock) end)
    sock
  end

  test "a request the hook refuses gets the hook's error, not a stream", %{port: port} do
    sock = subscribe(port, "&access_token=" <> jwt(%{"id" => 3}))

    response = SSETestClient.recv_until(sock, "Disabled ID --> 3")

    assert response =~ "HTTP/1.1 400"
    assert response =~ ~s("code":"P0001")
    refute response =~ "text/event-stream"
  end

  test "an anonymous request the hook lets through still streams", %{port: port} do
    sock = subscribe(port, "")

    response = SSETestClient.recv_until(sock, "text/event-stream")

    assert response =~ "HTTP/1.1 200"
  end

  test "a token the hook lets through still streams", %{port: port} do
    sock = subscribe(port, "&access_token=" <> jwt(%{"id" => 1}))

    response = SSETestClient.recv_until(sock, "text/event-stream")

    assert response =~ "HTTP/1.1 200"
  end
end
