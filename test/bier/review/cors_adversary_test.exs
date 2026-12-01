defmodule Bier.Adversary.CorsTest do
  @moduledoc """
  Adversarial tests for CORS preflights, changed in 4f22e51..a24779f (#181,
  `Bier.Plugs.Cors`, `answer_preflight/1`).

  Expected values are wai-cors's (`Network.Wai.Middleware.Cors.cors`, the
  middleware PostgREST v16.6 installs in `Cors.hs` with
  `corsIgnoreFailures = True`, `corsRequireOrigin = False`):

      case WAI.requestMethod r of
          "OPTIONS" → runExceptT (preflightHeaders policy) >>= \\case
              Left e → err e                       -- runApp: no CORS header at all
              Right headers → res $ WAI.responseLBS HTTP.ok200 (ch ⊕ headers) ""
          _ → addHeaders (ch ⊕ respCorsHeaders policy) app r respond

  `hdrReqMethod` fails when `Access-Control-Request-Method` is missing or is
  not, byte for byte, one of GET, POST, PATCH, PUT, DELETE, OPTIONS, HEAD; the
  origin is matched byte for byte against the allow-list.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "adv_cors"
  @origin "http://example.com"

  setup_all do
    base = Bier.ConformanceServer.base_opts()

    conn_opts =
      base
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    db = start_supervised!({Postgrex, conn_opts})

    for sql <- [
          "DROP SCHEMA IF EXISTS #{@schema} CASCADE",
          "CREATE SCHEMA #{@schema}",
          "CREATE TABLE #{@schema}.items (id int PRIMARY KEY, name text)",
          "INSERT INTO #{@schema}.items VALUES (1, 'one')",
          "CREATE FUNCTION #{@schema}.needs_arg(a int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT a $$"
        ] do
      Postgrex.query!(db, sql, [])
    end

    # base_opts allows http://example.com and http://example2.com
    {listed_pid, listed, listed_port} = start_instance(base, [])
    {open_pid, open, _port} = start_instance(base, server_cors_allowed_origins: nil)
    {empty_pid, empty, _port} = start_instance(base, server_cors_allowed_origins: "")

    on_exit(fn ->
      for pid <- [listed_pid, open_pid, empty_pid], Process.alive?(pid), do: stop_instance(pid)
      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{listed: listed, listed_port: listed_port, open: open, empty: empty}
  end

  defp start_instance(base, overrides) do
    port = TestPorts.free_port()

    opts =
      base
      |> Keyword.merge(
        name: :"adv_cors_#{System.unique_integer([:positive])}",
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: [@schema],
        db_tx_end: :commit
      )
      |> Keyword.merge(overrides)

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)
    {pid, "http://127.0.0.1:#{port}", port}
  end

  defp request!(method, url, headers) do
    Req.request!(method: method, url: url, headers: headers, retry: false, decode_body: false)
  end

  defp preflight!(base, path, origin, method, extra \\ []) do
    request!(:options, base <> path, [
      {"origin", origin},
      {"access-control-request-method", method} | extra
    ])
  end

  defp cors_headers(resp) do
    for name <- ~w(access-control-allow-origin access-control-allow-credentials
                   access-control-allow-methods access-control-allow-headers
                   access-control-max-age access-control-expose-headers),
        value = resp.headers[name],
        value not in [nil, []],
        into: %{},
        do: {name, value}
  end

  # One raw HTTP/1.1 request, for header shapes a client library normalizes.
  defp raw_request(port, lines) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)
    :ok = :gen_tcp.send(sock, [Enum.intersperse(lines, "\r\n"), "\r\n\r\n"])
    response = recv_all(sock, "")
    :gen_tcp.close(sock)
    response
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, data} -> recv_all(sock, acc <> data)
      {:error, _closed_or_timeout} -> acc
    end
  end

  @methods "GET, POST, PATCH, PUT, DELETE, OPTIONS, HEAD"

  describe "an instance with no allow-list" do
    test "answers a preflight 200 for any origin, with the wildcard and no credentials", %{
      open: open,
      empty: empty
    } do
      for base <- [open, empty],
          origin <- ["http://anywhere.example", "null", "file://", "http://example.com:8080"],
          path <- ["/rpc/needs_arg", "/items", "/", "/nope", "/a/b/c", "/rpc/nope", "/%ff"] do
        resp = preflight!(base, path, origin, "POST")

        assert {resp.status, resp.body, cors_headers(resp)} ==
                 {200, "",
                  %{
                    "access-control-allow-origin" => ["*"],
                    "access-control-allow-methods" => [@methods],
                    "access-control-max-age" => ["86400"]
                  }},
               "#{origin} #{path}"
      end
    end

    test "answers the request that follows with the wildcard too", %{open: open} do
      resp = request!(:get, open <> "/items", [{"origin", "null"}])

      assert resp.status == 200
      assert resp.headers["access-control-allow-origin"] == ["*"]
      assert resp.headers["access-control-allow-credentials"] in [nil, []]
    end
  end

  describe "an allow-listed origin" do
    test "is answered 200 for each method of the policy, on a path that would otherwise fail", %{
      listed: listed
    } do
      for method <- ~w(GET POST PATCH PUT DELETE OPTIONS HEAD) do
        resp = preflight!(listed, "/rpc/needs_arg", @origin, method)

        assert {resp.status, resp.body, cors_headers(resp)} ==
                 {200, "",
                  %{
                    "access-control-allow-origin" => [@origin],
                    "access-control-allow-credentials" => ["true"],
                    "access-control-allow-methods" => [@methods],
                    "access-control-max-age" => ["86400"]
                  }},
               method
      end
    end

    test "is answered whatever else the preflight carries", %{listed: listed} do
      for extra <- [
            [{"authorization", "Bearer not.a.jwt"}],
            [{"accept-profile", "no_such_schema"}],
            [{"content-profile", "no_such_schema"}],
            [{"prefer", "handling=strict, bogus=1"}],
            [{"accept", "application/x-nothing"}],
            [{"range", "5-1"}],
            [{"content-type", "application/x-nothing"}]
          ] do
        resp = preflight!(listed, "/items", @origin, "PATCH", extra)

        assert resp.status == 200, "#{inspect(extra)}: got #{resp.status}: #{resp.body}"
        assert resp.headers["access-control-allow-origin"] == [@origin]
      end

      # a query string that is not UTF-8, which the application answers with a 500
      resp = preflight!(listed, "/items?name=eq.%ff", @origin, "GET")
      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    end

    test "lists the requested headers after Authorization, then the simple ones", %{
      listed: listed
    } do
      resp =
        preflight!(listed, "/rpc/needs_arg", @origin, "POST", [
          {"access-control-request-headers", "content-type, X-Custom ,accept"}
        ])

      assert resp.status == 200

      assert resp.headers["access-control-allow-headers"] ==
               [
                 "Authorization, content-type, X-Custom, accept, Accept-Language, Content-Language"
               ]
    end
  end

  describe "what the middleware does not take for a preflight goes on to the application" do
    # `x `elem` supportedMethods`: a ByteString comparison.
    test "a requested method in another case, or not a method of the policy", %{listed: listed} do
      for method <- ["post", "Post", "TRACE", "CONNECT", "GET, POST", "*", "PROPFIND"] do
        resp = preflight!(listed, "/rpc/needs_arg", @origin, method)

        # the application's own answer for OPTIONS on a function that needs an
        # argument the request did not bring
        assert resp.status == 404, "#{method}: got #{resp.status}: #{resp.body}"

        assert Map.drop(cors_headers(resp), ["access-control-allow-origin"]) == %{},
               "#{method}: #{inspect(cors_headers(resp))}"
      end
    end

    test "an origin that differs from a listed one in case, port, scheme or a slash", %{
      listed: listed
    } do
      for origin <- [
            "HTTP://EXAMPLE.COM",
            "http://example.com/",
            "http://example.com:80",
            "https://example.com",
            "http://example.com.evil.test",
            "null",
            "http://example.com, http://example2.com"
          ] do
        resp = preflight!(listed, "/rpc/needs_arg", origin, "POST")

        assert resp.status == 404, "#{origin}: got #{resp.status}: #{resp.body}"

        assert Map.drop(cors_headers(resp), ["access-control-allow-origin"]) == %{},
               "#{origin}: #{inspect(cors_headers(resp))}"

        refute resp.headers["access-control-allow-origin"] == [origin]
      end
    end

    test "an empty Access-Control-Request-Method", %{listed_port: port} do
      response =
        raw_request(port, [
          "OPTIONS /rpc/needs_arg HTTP/1.1",
          "host: 127.0.0.1",
          "connection: close",
          "origin: #{@origin}",
          "access-control-request-method:"
        ])

      assert response =~ "HTTP/1.1 404", response
      refute String.downcase(response) =~ "access-control-allow-methods"
    end

    test "the first of two Access-Control-Request-Method headers decides", %{listed_port: port} do
      # `lookup` takes the first header of that name
      refused =
        raw_request(port, [
          "OPTIONS /rpc/needs_arg HTTP/1.1",
          "host: 127.0.0.1",
          "connection: close",
          "origin: #{@origin}",
          "access-control-request-method: TRACE",
          "access-control-request-method: POST"
        ])

      assert refused =~ "HTTP/1.1 404", refused

      accepted =
        raw_request(port, [
          "OPTIONS /rpc/needs_arg HTTP/1.1",
          "host: 127.0.0.1",
          "connection: close",
          "origin: #{@origin}",
          "access-control-request-method: POST",
          "access-control-request-method: TRACE"
        ])

      assert accepted =~ "HTTP/1.1 200", accepted
    end

    @tag skip: "milmazz/bier#193"
    test "an OPTIONS with an Origin and no requested method gets no CORS header of the middleware's",
         %{
           listed: listed
         } do
      # The OPTIONS branch runs `preflightHeaders`, whose `hdrReqMethod` fails
      # on the missing header; with `corsIgnoreFailures` that is `runApp` — the
      # response is the application's own, untouched. The expose-headers and
      # credentials headers belong to the non-OPTIONS branch.
      resp = request!(:options, listed <> "/items", [{"origin", @origin}])

      assert resp.status == 200

      assert Map.drop(cors_headers(resp), ["access-control-allow-origin"]) == %{},
             inspect(cors_headers(resp))
    end
  end

  describe "a request that is not a preflight" do
    test "is not short-circuited by the headers of one", %{listed: listed} do
      # only OPTIONS is a preflight
      resp =
        request!(:get, listed <> "/items", [
          {"origin", @origin},
          {"access-control-request-method", "POST"}
        ])

      assert resp.status == 200
      assert resp.body =~ ~s("id":1)
      assert resp.headers["access-control-allow-origin"] == [@origin]
      assert resp.headers["access-control-allow-methods"] in [nil, []]
      assert [_] = resp.headers["access-control-expose-headers"]
    end

    test "a write after its preflight is still judged by the application", %{listed: listed} do
      assert preflight!(listed, "/rpc/needs_arg", @origin, "POST").status == 200

      resp =
        Req.request!(
          method: :post,
          url: listed <> "/rpc/needs_arg",
          json: %{},
          headers: [{"origin", @origin}],
          retry: false,
          decode_body: false
        )

      assert resp.status == 404
      assert resp.headers["access-control-allow-origin"] == [@origin]
    end
  end

  # The instance is linked to the process that started it, and that process is
  # gone by the time `on_exit` runs: the instance may be alive when asked and
  # already stopped when told to stop.
  defp stop_instance(pid) do
    Supervisor.stop(pid)
  catch
    :exit, _reason -> :ok
  end
end
