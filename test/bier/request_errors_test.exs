defmodule Bier.RequestErrorsTest do
  @moduledoc """
  Input that used to raise inside the request process (#178).

  Each of these is something a client can send, or a function can return, that
  made a clause fail to match or a header refuse its value. Bandit then answered
  a bare 500 — no `{code, message, details, hint}` envelope, no CORS headers —
  and logged a stack trace. None took the instance down; each has a proper
  answer, given here.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "req_errors_test"
  @secret "reallyreallyreallyreallyverysafe"

  setup_all do
    base = Bier.ConformanceServer.base_opts()

    conn_opts =
      base
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    {:ok, db} = Postgrex.start_link(conn_opts)

    for sql <- [
          "DROP SCHEMA IF EXISTS #{@schema} CASCADE",
          "CREATE SCHEMA #{@schema}",
          "CREATE TABLE #{@schema}.items (id int PRIMARY KEY, name text)",
          "INSERT INTO #{@schema}.items VALUES (1, 'one'), (2, 'two'), (3, 'three')",
          """
          CREATE TABLE #{@schema}.tasks (
            id int PRIMARY KEY,
            item_id int REFERENCES #{@schema}.items (id),
            name text
          )
          """,
          "INSERT INTO #{@schema}.tasks VALUES (1, 1, 'a'), (2, 1, 'b'), (3, 1, 'c'), (4, 2, 'd')",
          "CREATE TABLE #{@schema}.people (id int PRIMARY KEY, born int)",
          "INSERT INTO #{@schema}.people VALUES (1, 1990), (2, 2015)",
          # A computed field that is not text.
          """
          CREATE FUNCTION #{@schema}.age(#{@schema}.people) RETURNS int LANGUAGE sql STABLE AS
          $$ SELECT 2026 - $1.born $$
          """,
          """
          CREATE FUNCTION #{@schema}.list_items() RETURNS SETOF #{@schema}.items
          LANGUAGE sql STABLE AS $$ SELECT * FROM #{@schema}.items $$
          """,
          """
          CREATE FUNCTION #{@schema}.nap(seconds float8) RETURNS void LANGUAGE sql VOLATILE AS
          $$ SELECT pg_sleep(seconds) $$
          """,
          """
          CREATE FUNCTION #{@schema}.raise_pt(code text) RETURNS int LANGUAGE plpgsql AS $$
          BEGIN
            RAISE EXCEPTION 'custom status' USING ERRCODE = 'PT' || code, DETAIL = 'd', HINT = 'h';
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.raise_pgrst(status int) RETURNS int LANGUAGE plpgsql AS $$
          BEGIN
            RAISE sqlstate 'PGRST' USING
              message = '{"code":"X1","message":"custom status","details":"d","hint":"h"}',
              detail = format('{"status":%s,"headers":{}}', status);
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.bad_header() RETURNS int LANGUAGE plpgsql AS $$
          BEGIN
            PERFORM set_config('response.headers', '[{"X-Note": "a' || chr(13) || chr(10) || 'b"}]', true);
            RETURN 1;
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.bad_second_cookie() RETURNS int LANGUAGE plpgsql AS $$
          BEGIN
            PERFORM set_config(
              'response.headers',
              '[{"Set-Cookie": "a=1"}, {"Set-Cookie": "b=2' || chr(13) || chr(10) || 'X-Injected: 1"}]',
              true);
            RETURN 1;
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.bad_header_name() RETURNS int LANGUAGE plpgsql AS $$
          BEGIN
            PERFORM set_config('response.headers', '[{"X Bad Name": "v"}]', true);
            RETURN 1;
          END $$
          """,
          "CREATE FUNCTION #{@schema}.null_root() RETURNS json LANGUAGE sql STABLE AS $$ SELECT NULL::json $$",
          "GRANT USAGE ON SCHEMA #{@schema} TO postgrest_test_anonymous, postgrest_test_author",
          "GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA #{@schema} TO postgrest_test_anonymous"
        ] do
      Postgrex.query!(db, sql, [])
    end

    auth_base = Keyword.put(Bier.ConformanceServer.auth_opts(), :db_pre_request, nil)

    instances = %{
      plain: start_instance!(base, "plain", db_tx_end: :commit),
      auth: start_instance!(auth_base, "auth", db_tx_end: :commit),
      tiny: start_instance!(auth_base, "tiny", pool_size: 1),
      null_root: start_instance!(base, "null_root", db_root_spec: "null_root")
    }

    on_exit(fn ->
      for {_label, {pid, _base, _port}} <- instances,
          Process.alive?(pid),
          do: stop_instance(pid)

      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    Map.new(instances, fn {label, {_pid, base_url, port}} ->
      {label, %{base: base_url, port: port}}
    end)
    |> Map.put(:db, db)
  end

  defp start_instance!(base, label, overrides) do
    port = TestPorts.free_port()
    name = :"req_errors_#{label}_#{System.unique_integer([:positive])}"

    opts =
      base
      |> Keyword.merge(
        name: name,
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: [@schema]
      )
      |> Keyword.merge(overrides)

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)
    {pid, "http://127.0.0.1:#{port}", port}
  end

  defp request!(method, url, opts) do
    Req.request!([method: method, url: url, retry: false, decode_body: false] ++ opts)
  end

  defp get!(base, path, opts \\ []), do: request!(:get, base <> path, opts)

  defp decode!(body), do: Bier.json_library().decode!(body)

  defp rows!(resp) do
    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    decode!(resp.body)
  end

  defp assert_envelope(resp, status, code) do
    assert resp.status == status, "expected #{status}, got #{resp.status}: #{resp.body}"
    assert %{"code" => ^code} = decode!(resp.body)
  end

  # One raw HTTP/1.1 request, for bytes an HTTP client library would refuse to send.
  defp raw_request(port, lines) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)
    :ok = :gen_tcp.send(sock, [Enum.intersperse(lines, "\r\n"), "\r\n\r\n"])
    {:ok, response} = :gen_tcp.recv(sock, 0, 5_000)
    :gen_tcp.close(sock)
    response
  end

  describe "Content-Location" do
    test "a line break in a filter value is a filter value, not a header error",
         %{plain: %{base: base}} do
      for encoded <- ["%0A", "%0D", "%0D%0AX-Injected%3A%201"] do
        resp = get!(base, "/items?name=eq.a#{encoded}b")

        assert resp.status == 200, "#{encoded} got #{resp.status}: #{resp.body}"
        assert resp.body == "[]"
        assert resp.headers["content-location"] == ["/items?name=eq.a#{encoded}b"]
        refute Map.has_key?(resp.headers, "x-injected")
      end
    end

    test "a NUL byte is PostgreSQL's error to report, with an envelope", %{plain: %{base: base}} do
      assert_envelope(get!(base, "/items?name=eq.a%00b"), 400, "22021")
    end

    # Upstream's `qsCanonical` (`HTTP.urlEncodeVars` over the decoded pairs,
    # sorted by key): everything but letters, digits and `-_.~` is escaped, a
    # repeated key lists its values under one name, and a key with no value
    # still gets its `=`.
    test "is the canonical query, percent-encoded", %{plain: %{base: base}} do
      for {query, canonical} <- [
            {"select=id,name&id=eq.1", "id=eq.1&select=id%2Cname"},
            {"name=eq.a%20b", "name=eq.a%20b"},
            {"name=eq.a+b", "name=eq.a%20b"},
            {"id=gt.1&select=id&id=lt.3", "id=gt.1,lt.3&select=id"},
            {"order=id.desc&limit=1", "limit=1&order=id.desc"},
            {"name=like.*%C3%A9*", "name=like.%2A%C3%A9%2A"}
          ] do
        resp = get!(base, "/items?" <> query)

        assert resp.status == 200, "#{query} got #{resp.status}: #{resp.body}"
        assert resp.headers["content-location"] == ["/items?" <> canonical]
      end
    end

    test "with no query is the path alone", %{plain: %{base: base}} do
      assert get!(base, "/items").headers["content-location"] == ["/items"]
    end
  end

  describe "bytes that are not UTF-8" do
    test "in a request header, with auth configured", %{auth: %{port: port}} do
      response =
        raw_request(port, [
          "GET /items?id=eq.1 HTTP/1.1",
          "host: 127.0.0.1",
          "connection: close",
          <<"x-note: caf", 0xE9>>,
          <<"cookie: who=caf", 0xE9>>
        ])

      assert response =~ "HTTP/1.1 200"
      assert response =~ ~s([{"id":1,"name":"one"}])
    end

    test "in the path", %{plain: %{base: base}} do
      assert_envelope(get!(base, "/caf%E9"), 404, "PGRST205")
      assert_envelope(get!(base, "/%ff"), 404, "PGRST205")
      assert_envelope(get!(base, "/rpc/caf%E9"), 404, "PGRST202")
    end

    test "in a form body", %{plain: %{base: base}} do
      resp =
        request!(:post, base <> "/items",
          body: <<"id=9&name=caf", 0xE9>>,
          headers: [{"content-type", "application/x-www-form-urlencoded"}]
        )

      assert resp.status in [400, 409], "got #{resp.status}: #{resp.body}"
      assert %{"code" => _} = decode!(resp.body)
    end

    test "in a CSV body", %{plain: %{base: base}} do
      resp =
        request!(:post, base <> "/items",
          body: <<"id,name\n9,caf", 0xE9, "\n">>,
          headers: [{"content-type", "text/csv"}]
        )

      assert resp.status in [400, 409], "got #{resp.status}: #{resp.body}"
      assert %{"code" => _} = decode!(resp.body)
    end
  end

  describe "a repeated query parameter" do
    # `lookupParam` (`QueryParams.hs`) is `L.lookup`: the first occurrence.
    test "select, columns and on_conflict take the first", %{plain: %{base: base}} do
      assert rows!(get!(base, "/items?select=id&select=name&id=eq.1")) == [%{"id" => 1}]

      resp =
        request!(
          :post,
          base <> "/items?columns=id,name&columns=id&on_conflict=id&on_conflict=name",
          json: %{id: 1, name: "uno"},
          headers: [{"prefer", "resolution=merge-duplicates, return=representation"}]
        )

      assert resp.status in [200, 201], "got #{resp.status}: #{resp.body}"
      assert [%{"id" => 1, "name" => "uno"}] = decode!(resp.body)
      request!(:patch, base <> "/items?id=eq.1", json: %{name: "one"})
    end

    # The ranges are a `HM.fromList` of the limit and offset params: the last.
    test "limit and offset take the last", %{plain: %{base: base}} do
      assert length(rows!(get!(base, "/items?limit=1&limit=2&order=id"))) == 2

      assert rows!(get!(base, "/items?select=id&order=id&offset=2&offset=1&limit=1")) ==
               [%{"id" => 2}]
    end

    test "on an embed: every filter applies, every logic tree applies", %{plain: %{base: base}} do
      assert rows!(get!(base, "/items?select=id,tasks(id)&id=eq.1&tasks.id=gt.1&tasks.id=lt.3")) ==
               [%{"id" => 1, "tasks" => [%{"id" => 2}]}]

      assert rows!(
               get!(
                 base,
                 "/items?select=id,tasks(id)&id=eq.1" <>
                   "&tasks.or=(id.eq.1,id.eq.2)&tasks.or=(id.eq.2,id.eq.3)"
               )
             ) == [%{"id" => 1, "tasks" => [%{"id" => 2}]}]

      assert rows!(
               get!(
                 base,
                 "/items?select=id,tasks(id)&id=eq.1&tasks.limit=1&tasks.limit=2&tasks.order=id"
               )
             ) ==
               [%{"id" => 1, "tasks" => [%{"id" => 1}, %{"id" => 2}]}]
    end
  end

  describe "a filter" do
    test "with an unknown quantifier is a parse error", %{plain: %{base: base}} do
      assert_envelope(get!(base, "/items?id=eq(foo).1"), 400, "PGRST100")
      assert_envelope(get!(base, "/items?name=like(some).a"), 400, "PGRST100")

      assert rows!(get!(base, "/items", params: [select: "id", id: "eq(any).{1,2}", order: "id"])) ==
               [%{"id" => 1}, %{"id" => 2}]
    end

    test "on a computed field compares in the field's own type", %{plain: %{base: base}} do
      assert rows!(get!(base, "/people?select=id&age=gt.18")) == [%{"id" => 1}]
      assert rows!(get!(base, "/people?select=id&age=eq.11")) == [%{"id" => 2}]

      assert rows!(get!(base, "/people?select=id&age=in.(11,36)&order=id")) == [
               %{"id" => 1},
               %{"id" => 2}
             ]
    end

    test "that does not parse, on a call returning SETOF relation", %{plain: %{base: base}} do
      assert_envelope(get!(base, "/rpc/list_items?id=is.bogus"), 400, "PGRST100")
      assert rows!(get!(base, "/rpc/list_items?select=id&id=eq.2")) == [%{"id" => 2}]
    end
  end

  describe "a body" do
    # `payloadAttributes` (`Payload.hs`): an array must hold objects, all with
    # the first one's keys.
    test "that is an array of something other than objects", %{plain: %{base: base}, db: db} do
      for body <- ["[1,2]", "[1]", ~s([{"id": 9}, 2]), ~s(["a"])] do
        resp =
          request!(:post, base <> "/items",
            body: body,
            headers: [{"content-type", "application/json"}]
          )

        assert_envelope(resp, 400, "PGRST102")
      end

      assert %{rows: [[3]]} =
               Postgrex.query!(db, "SELECT count(*)::int FROM #{@schema}.items", [])
    end
  end

  describe "a write whose key does not parse" do
    test "PUT answers with the cast error, not an aborted transaction", %{plain: %{base: base}} do
      resp = request!(:put, base <> "/items?id=eq.abc", json: %{id: "abc", name: "x"})

      assert_envelope(resp, 400, "22P02")
    end

    test "an upsert on an unknown on_conflict column", %{plain: %{base: base}} do
      resp =
        request!(:post, base <> "/items?on_conflict=nope",
          json: %{id: 1, name: "x"},
          headers: [{"prefer", "resolution=merge-duplicates"}]
        )

      assert resp.status == 400, "got #{resp.status}: #{resp.body}"
      assert %{"code" => code} = decode!(resp.body)
      assert code in ["42703", "42P10"]
    end
  end

  describe "what a function returns" do
    test "a NULL db-root-spec is the JSON null", %{null_root: %{base: base}} do
      resp = get!(base, "/")

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.body == "null"
    end

    test "a header value with a line break is PGRST111, raised before the commit",
         %{plain: %{base: base}} do
      for function <- ["bad_header", "bad_second_cookie", "bad_header_name"] do
        resp = request!(:post, base <> "/rpc/" <> function, json: %{})

        assert_envelope(resp, 500, "PGRST111")
        refute Map.has_key?(resp.headers, "x-injected")
      end
    end
  end

  # A status with no reason phrase registered cannot be written: the server
  # asks `Plug.Conn.Status` for one and that raises. A raise naming such a
  # status used to end in a bare 500, its message, details and hint lost. It
  # keeps its envelope and is answered as a 500; a host application makes the
  # status sendable with `config :plug, :statuses`.
  describe "a raise naming a status the server cannot send" do
    test "as PT<nnn> keeps its envelope", %{plain: %{base: base}} do
      resp = request!(:post, base <> "/rpc/raise_pt", json: %{code: "420"})

      assert resp.status == 500, "got #{resp.status}: #{inspect(resp.body)}"

      assert %{"code" => "PT420", "message" => "custom status", "details" => "d", "hint" => "h"} =
               decode!(resp.body)
    end

    test "in a PGRST raise's status keeps its envelope", %{plain: %{base: base}} do
      resp = request!(:post, base <> "/rpc/raise_pgrst", json: %{status: 420})

      assert resp.status == 500, "got #{resp.status}: #{inspect(resp.body)}"

      assert %{"code" => "X1", "message" => "custom status", "details" => "d", "hint" => "h"} =
               decode!(resp.body)
    end

    test "a status the server can send is sent", %{plain: %{base: base}} do
      assert request!(:post, base <> "/rpc/raise_pt", json: %{code: "402"}).status == 402
      assert request!(:post, base <> "/rpc/raise_pgrst", json: %{status: 402}).status == 402
    end
  end

  describe "the root document" do
    test "for a role that does not exist is an error envelope", %{auth: %{base: base}} do
      {_meta, token} =
        @secret
        |> JOSE.JWK.from_oct()
        |> JOSE.JWT.sign(%{"alg" => "HS256"}, %{"role" => "no_such_role_here"})
        |> JOSE.JWS.compact()

      resp = get!(base, "/", headers: [{"authorization", "Bearer " <> token}])

      assert resp.status in [400, 401, 403], "got #{resp.status}: #{resp.body}"
      assert %{"code" => _, "message" => message} = decode!(resp.body)
      assert message =~ "no_such_role_here"
    end
  end

  describe "a pool with no connection to give" do
    @tag timeout: 60_000
    test "answers with the error envelope on every path", %{tiny: %{base: base}} do
      # The instance's one connection is held for long enough that the request
      # behind it is dropped from the checkout queue.
      holder = Task.async(fn -> request!(:post, base <> "/rpc/nap", json: %{seconds: 6}) end)
      Process.sleep(300)

      waiting = [
        Task.async(fn -> get!(base, "/items") end),
        Task.async(fn -> request!(:post, base <> "/rpc/list_items", json: %{}) end),
        Task.async(fn -> request!(:post, base <> "/items", json: %{id: 77, name: "x"}) end),
        # The root document asks the catalog what the role may see.
        Task.async(fn -> get!(base, "/") end)
      ]

      for resp <- Task.await_many(waiting, 30_000) do
        assert resp.status in [500, 503, 504], "got #{resp.status}: #{resp.body}"
        assert %{"code" => "PGRST" <> _, "message" => _} = decode!(resp.body)
      end

      assert Task.await(holder, 30_000).status == 204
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
