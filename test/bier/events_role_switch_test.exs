defmodule Bier.EventsRoleSwitchTest do
  @moduledoc """
  Issue #183: the events endpoint entered the request's auth context — the
  role switch and the `request.*` settings — only when `db_pre_request` was
  configured, because running that hook was the only reason it opened the
  context at all. Without a hook, a signed token naming a role the connecting
  role cannot assume, or one that does not exist, was handed a `channel=`
  stream that `GET /<relation>` would have refused (channels are not
  role-gated, and only `table=` subscriptions check role membership).

  The context is now entered whenever auth is configured, so the endpoint
  refuses exactly the tokens the rest of the API refuses, with the same answer.
  """
  use ExUnit.Case, async: false

  alias Bier.SSETestClient
  alias Bier.TestPorts

  @moduletag :integration

  @secret "reallyreallyreallyreallyverysafe"
  @channel "events_role_switch"
  @authenticator "bier_events_role_switch_authn"
  @password "bier_events_role_switch_pw"

  defp superuser_opts do
    Bier.ConformanceServer.base_opts()
    |> Keyword.take([:hostname, :port, :database, :username, :password])
    |> Keyword.put(:pool_size, 1)
  end

  # A connecting role as a deployment would have it: not a superuser, allowed
  # to become the anonymous role and nothing else.
  setup_all do
    {:ok, db} = Postgrex.start_link(superuser_opts())
    Postgrex.query!(db, "DROP ROLE IF EXISTS #{@authenticator}", [])

    Postgrex.query!(
      db,
      "CREATE ROLE #{@authenticator} LOGIN NOINHERIT PASSWORD '#{@password}'",
      []
    )

    Postgrex.query!(db, "GRANT postgrest_test_anonymous TO #{@authenticator}", [])
    GenServer.stop(db)

    superuser = superuser_opts()

    on_exit(fn ->
      {:ok, cleanup} = Postgrex.start_link(superuser)
      # Best effort: the next run's setup drops the role again before using it.
      _ = Postgrex.query(cleanup, "DROP ROLE IF EXISTS #{@authenticator}", [])
      GenServer.stop(cleanup)
    end)

    :ok
  end

  defp boot(extra) do
    port = TestPorts.free_port()

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: :"events_role_switch_#{System.unique_integer([:positive])}",
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: ["test"],
        db_profile_default: nil,
        db_profile_schemas: nil,
        events_channels: [@channel],
        events_heartbeat_interval: 50
      )
      |> Keyword.merge(extra)

    start_supervised!({Bier, opts})
    TestPorts.wait_until_listening(port)
    port
  end

  defp authenticated(extra \\ []) do
    boot(
      [
        username: @authenticator,
        password: @password,
        jwt_secret: @secret,
        db_anon_role: "postgrest_test_anonymous"
      ] ++ extra
    )
  end

  defp token(claims), do: SSETestClient.sign_hs256(claims, @secret)

  defp get(port, path, token) do
    Req.get!("http://127.0.0.1:#{port}#{path}",
      headers: [{"authorization", "Bearer " <> token}],
      retry: false,
      receive_timeout: 2_000
    )
  end

  # The events endpoint answers either with an error document or with a stream
  # that never ends, so it is read off a raw socket: up to the end of the
  # error's JSON body, or to the stream's opening comment.
  defp events(port, query, subscription \\ "channel=#{@channel}") do
    sock = SSETestClient.connect_sse(port, "/events?" <> subscription <> query)
    on_exit(fn -> :gen_tcp.close(sock) end)

    text = SSETestClient.recv_until(sock, ~r/\}$|: connected/)
    [_, status] = Regex.run(~r{^HTTP/1\.1 (\d+)}, text)

    %{status: String.to_integer(status), text: text}
  end

  defp opens_stream?(port, query) do
    response = events(port, query)
    response.status == 200 and response.text =~ "text/event-stream"
  end

  describe "a channel-only subscription, with auth configured and no db_pre_request" do
    test "is refused when the token names a role the connecting role cannot assume" do
      port = authenticated()
      # Exists, but was never granted to the authenticator.
      token = token(%{"role" => "postgrest_test_author"})

      api = get(port, "/items", token)
      assert api.status == 403
      assert api.body["code"] == "42501"

      events = events(port, "&access_token=" <> token)
      assert events.status == api.status
      assert events.text =~ ~s("code":"42501")
      assert events.text =~ "permission denied to set role"
      refute events.text =~ "text/event-stream"
    end

    test "is refused when the token names a role that does not exist" do
      port = authenticated()
      token = token(%{"role" => "no_such_role_for_events"})

      api = get(port, "/items", token)
      assert api.status == 401
      assert api.body["code"] == "22023"

      events = events(port, "&access_token=" <> token)
      assert events.status == api.status
      assert events.text =~ ~s("code":"22023")
      assert events.text =~ "does not exist"
      refute events.text =~ "text/event-stream"
    end

    # The switch comes before any subscription is looked at, so a `table=`
    # request gets the same answer — not the `404 BIER003` its table would
    # earn on this instance, which has no publication at all.
    test "and so is a table subscription, before any table check" do
      port = authenticated()
      token = token(%{"role" => "postgrest_test_author"})

      events = events(port, "&access_token=" <> token, "table=items")

      assert events.status == 403
      assert events.text =~ ~s("code":"42501")
      refute events.text =~ "BIER003"
    end

    test "still streams for a token whose role can be assumed" do
      port = authenticated()

      assert opens_stream?(
               port,
               "&access_token=" <> token(%{"role" => "postgrest_test_anonymous"})
             )
    end

    test "still streams for an anonymous request" do
      assert opens_stream?(authenticated(), "")
    end
  end

  test "an instance with no auth configured still opens no auth context" do
    # No jwt_secret and no anon role: there is no role to switch to, and the
    # token is not looked at — here or on any other endpoint.
    port = boot(jwt_secret: nil, db_anon_role: nil)

    assert opens_stream?(port, "&access_token=" <> token(%{"role" => "no_such_role_for_events"}))
  end
end
