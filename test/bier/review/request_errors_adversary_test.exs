defmodule Bier.Adversary.RequestErrorsTest do
  @moduledoc """
  Adversarial tests for client input that used to raise (#178), changed in
  4f22e51..a24779f: repeated query parameters, unknown quantifiers and other
  unrenderable filters on every path that renders one, bytes that are not
  UTF-8, `Content-Location`, filters on computed fields, and statuses a
  function asks for.

  Expected values are PostgREST v16.6's (`QueryParams.parse`, `addOrders` /
  `addLogicTrees` in `Plan.hs`, `getPayload` / `payloadAttributes` in
  `Payload.hs`, `overrideStatusHeaders` in `Response.hs`) or PostgreSQL's.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "adv_req"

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
          "CREATE TABLE #{@schema}.items (id int PRIMARY KEY, name text, qty int)",
          "CREATE TABLE #{@schema}.tags (id int PRIMARY KEY, item_id int REFERENCES #{@schema}.items(id), label text)",
          "CREATE TABLE #{@schema}.people (id int PRIMARY KEY, born int, nick text)",
          "CREATE TABLE #{@schema}.journal (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, note text)",
          """
          CREATE FUNCTION #{@schema}.age(#{@schema}.people) RETURNS int LANGUAGE sql STABLE AS
          $$ SELECT 2026 - $1.born $$
          """,
          """
          CREATE FUNCTION #{@schema}.adult(#{@schema}.people) RETURNS boolean LANGUAGE sql STABLE AS
          $$ SELECT 2026 - $1.born >= 18 $$
          """,
          """
          CREATE FUNCTION #{@schema}.nicks(#{@schema}.people) RETURNS text[] LANGUAGE sql STABLE AS
          $$ SELECT ARRAY[$1.nick, upper($1.nick)] $$
          """,
          """
          CREATE FUNCTION #{@schema}.born_on(#{@schema}.people) RETURNS date LANGUAGE sql STABLE AS
          $$ SELECT make_date($1.born, 1, 1) $$
          """,
          "CREATE FUNCTION #{@schema}.echo(a text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT a $$",
          """
          CREATE FUNCTION #{@schema}.list_items() RETURNS SETOF #{@schema}.items
          LANGUAGE sql STABLE AS $$ SELECT * FROM #{@schema}.items $$
          """,
          """
          CREATE FUNCTION #{@schema}.write_then_status(code int) RETURNS int LANGUAGE plpgsql VOLATILE AS $$
          BEGIN
            INSERT INTO #{@schema}.journal (note) VALUES ('status ' || code);
            PERFORM set_config('response.status', code::text, true);
            RETURN code;
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.raise_pt(code text) RETURNS int LANGUAGE plpgsql VOLATILE AS $$
          BEGIN
            RAISE EXCEPTION 'custom status' USING ERRCODE = 'PT' || code, DETAIL = 'd', HINT = 'h';
          END $$
          """
        ] do
      Postgrex.query!(db, sql, [])
    end

    port = TestPorts.free_port()

    opts =
      Keyword.merge(base,
        name: :"adv_req_#{System.unique_integer([:positive])}",
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: [@schema],
        db_tx_end: :commit
      )

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)

    on_exit(fn ->
      if Process.alive?(pid), do: stop_instance(pid)
      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{base: "http://127.0.0.1:#{port}", port: port, db: db}
  end

  setup %{db: db} do
    for sql <- [
          "TRUNCATE #{@schema}.tags, #{@schema}.items, #{@schema}.people, #{@schema}.journal RESTART IDENTITY CASCADE",
          "INSERT INTO #{@schema}.items VALUES (1, 'one', 10), (2, 'two', 20), (3, 'three', 30)",
          "INSERT INTO #{@schema}.tags VALUES (1, 1, 'a'), (2, 1, 'b'), (3, 1, 'c'), (4, 2, 'd')",
          "INSERT INTO #{@schema}.people VALUES (1, 1990, 'al'), (2, 2015, 'bo')"
        ] do
      Postgrex.query!(db, sql, [])
    end

    :ok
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

  defp ids!(resp), do: Enum.map(rows!(resp), & &1["id"])

  defp assert_envelope(resp, status, code) do
    assert resp.status == status, "expected #{status}, got #{resp.status}: #{resp.body}"
    assert %{"code" => ^code} = decode!(resp.body)
  end

  # Any answer but a bare failure: a 4xx, or a 5xx that at least says why.
  defp assert_answered(resp, label) do
    assert resp.status in 400..599, "#{label}: got #{resp.status}: #{resp.body}"

    assert match?({:ok, %{"code" => _, "message" => _}}, Bier.json_library().decode(resp.body)),
           "#{label}: #{resp.status} with no envelope: #{inspect(resp.body)}"
  end

  defp count(db, table, where) do
    %{rows: [[n]]} =
      Postgrex.query!(db, "SELECT count(*) FROM #{@schema}.#{table} WHERE #{where}", [])

    n
  end

  # One raw HTTP/1.1 request, for bytes an HTTP client library would refuse to
  # send. Returns `{status, body}`.
  defp raw_request(port, lines, body \\ "") do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)
    :ok = :gen_tcp.send(sock, [Enum.intersperse(lines, "\r\n"), "\r\n\r\n", body])
    response = recv_all(sock, "")
    :gen_tcp.close(sock)

    assert ["HTTP/1.1 " <> status_line | _] = String.split(response, "\r\n", parts: 2),
           "no HTTP response: #{inspect(response)}"

    {status, _} = Integer.parse(status_line)

    resp_body =
      case :binary.split(response, "\r\n\r\n") do
        [_head, rest] -> rest
        [_head] -> ""
      end

    {status, resp_body}
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, data} -> recv_all(sock, acc <> data)
      {:error, _closed_or_timeout} -> acc
    end
  end

  defp assert_raw_answered({status, body}, label) do
    assert status in 200..499 or
             match?({:ok, %{"code" => _}}, Bier.json_library().decode(body)),
           "#{label}: #{status} with no envelope: #{inspect(body)}"
  end

  describe "a repeated order parameter" do
    # `addOrders` (`Plan.hs`): `foldr addOrderToNode (Right rReq) qsOrder`, and
    # `addOrderToNode` REPLACES the node's order (`Node q{order = …}`). `foldr`
    # applies the last element first, so the FIRST `order=` of the query string
    # is the one left standing — as `L.lookup` leaves the first `select=`.
    test "at the root: the first one orders the rows", %{base: base} do
      assert ids!(get!(base, "/items?select=id&order=id.desc&order=id.asc")) == [3, 2, 1]
      assert ids!(get!(base, "/items?select=id&order=id.asc&order=id.desc")) == [1, 2, 3]
    end

    test "on an embed: the first one orders the embedded rows", %{base: base} do
      path = "/items?select=id,tags(id)&id=eq.1"

      assert rows!(get!(base, path <> "&tags.order=id.desc&tags.order=id.asc")) ==
               [%{"id" => 1, "tags" => [%{"id" => 3}, %{"id" => 2}, %{"id" => 1}]}]
    end

    test "on a call returning SETOF relation", %{base: base} do
      assert ids!(get!(base, "/rpc/list_items?select=id&order=id.desc&order=id.asc")) == [3, 2, 1]
    end

    test "is not a crash in any combination", %{base: base} do
      for query <- [
            "order=id&order=",
            "order=&order=id",
            "order=id.desc&order=name&order=qty",
            "select=id,tags(id)&tags.order=id&tags.order=&order=id&order=id.desc"
          ] do
        resp = get!(base, "/items?" <> query)
        assert resp.status == 200, "#{query}: got #{resp.status}: #{resp.body}"
      end
    end
  end

  describe "other repeated parameters" do
    # `addLogicTrees`: every tree is consed onto the node's `where_`.
    test "every root logic tree applies", %{base: base} do
      assert ids!(get!(base, "/items?select=id&or=(id.eq.1,id.eq.2)&or=(id.eq.2,id.eq.3)")) == [2]

      assert ids!(
               get!(base, "/items?select=id&and=(id.gt.1)&and=(id.lt.3)&not.or=(id.eq.9,id.eq.8)")
             ) ==
               [2]

      assert ids!(
               get!(
                 base,
                 "/items?select=id&order=id&not.and=(id.eq.1,qty.eq.10)&not.and=(id.eq.3,qty.eq.30)"
               )
             ) == [2]
    end

    test "a call takes the last value of a repeated argument, and the first select", %{base: base} do
      assert rows!(get!(base, "/rpc/echo?a=x&a=y")) == "y"
      assert rows!(get!(base, "/rpc/list_items?select=id&select=name&id=eq.1")) == [%{"id" => 1}]
      assert length(rows!(get!(base, "/rpc/list_items?limit=1&limit=2"))) == 2
    end

    test "a repeated embedded offset takes the last", %{base: base} do
      assert rows!(
               get!(
                 base,
                 "/items?select=id,tags(id)&id=eq.1&tags.order=id&tags.offset=2&tags.offset=1"
               )
             ) ==
               [%{"id" => 1, "tags" => [%{"id" => 2}, %{"id" => 3}]}]
    end
  end

  describe "a parameter with no = sign" do
    test "is not a filter, and is in the canonical query with an empty value", %{base: base} do
      # `nonemptyParams = mapMaybe (\(k, v) -> (k,) <$> v) qParams`: a key with
      # no value is not among the filters, the orders or the ranges. The
      # canonical query still lists it: `qsCanonical <$> parse True "a=1&c=3&b=2&d"`
      # is `"a=1&b=2&c=3&d="` (the doctest of `QueryParams.parse`).
      resp = get!(base, "/items?select=id&order=id&flag")

      assert ids!(resp) == [1, 2, 3]
      assert resp.headers["content-location"] == ["/items?flag=&order=id&select=id"]
    end
  end

  describe "a filter that cannot be rendered" do
    # `%7B` / `%7D` are `{` / `}`, which Req will not put in a request target.
    @bad_filters [
      "id=eq(bogus).1",
      "id=eq(ANY).%7B1%7D",
      "id=eq().1",
      "id=eq(any.1",
      "name=is.bogus",
      "id=not.eq(bogus).1",
      "or=(id.eq(bogus).1,id.eq.2)",
      "and=(name.is.bogus)",
      "id=bogus.1",
      "id=eq(any)",
      "name=like(bogus).a*",
      "name=match(bogus).a",
      "or=(name.like(bogus).a*)"
    ]

    # Every request that is NOT answered with a 4xx/5xx carrying an envelope.
    defp not_answered(requests) do
      for {label, resp} <- requests,
          not (resp.status in 400..599 and
                 match?({:ok, %{"code" => _}}, Bier.json_library().decode(resp.body))),
          do: {label, resp.status, String.slice(resp.body, 0, 80)}
    end

    test "is a 4xx with an envelope on a read, a count and a plan", %{base: base} do
      requests =
        for filter <- @bad_filters,
            {label, path, headers} <- [
              {"GET", "/items?", []},
              {"count=exact", "/items?limit=0&", [{"prefer", "count=exact"}]},
              {"count=planned", "/items?", [{"prefer", "count=planned"}]},
              {"plan", "/items?", [{"accept", "application/vnd.pgrst.plan+json"}]}
            ] do
          {"#{label} #{filter}", get!(base, path <> filter, headers: headers)}
        end

      assert not_answered(requests) == []
    end

    test "is a 4xx on a HEAD", %{base: base} do
      statuses =
        for filter <- @bad_filters,
            resp = request!(:head, base <> "/items?" <> filter, []),
            resp.status not in 400..499,
            do: {filter, resp.status}

      assert statuses == []
    end

    test "is a parse error where upstream's parser refuses the operator", %{base: base} do
      # `pOperation` (`QueryParams.hs`): a quantifier is `(any)` or `(all)`,
      # lower case, and is read only after a `quantOperator` — eq, gt, gte, lt,
      # lte, like, ilike, match, imatch. `in`, `is`, `isdistinct` and the
      # `simpleOperator`s (neq, cs, cd, ov, …) are followed by the `.`
      # delimiter and nothing else; the parser's own doctests have
      # `in().value` and `is().value` failing at the `(`.
      accepted =
        for filter <- [
              "id=eq(bogus).1",
              "id=eq(ANY).%7B1%7D",
              "id=eq().1",
              "id=in(any).(1,2)",
              "id=in(all).(1,2)",
              "id=in(bogus).(1,2)",
              "id=neq(any).%7B1%7D",
              "id=neq(any).1",
              "name=is(any).null",
              "id=isdistinct(any).1",
              "id=not.in(any).(1,2)",
              "or=(id.in(any).(1,2))"
            ],
            resp = get!(base, "/items?" <> filter),
            not (resp.status == 400 and
                   match?({:ok, %{"code" => "PGRST100"}}, Bier.json_library().decode(resp.body))),
            do: {filter, resp.status, String.slice(resp.body, 0, 60)}

      assert accepted == []
    end

    test "and such a filter does not select the rows of a PATCH or a DELETE", %{
      base: base,
      db: db
    } do
      # the same grammar reads a write's filters: 400, and nothing is written
      patch = request!(:patch, base <> "/items?id=in(any).(1,2)", json: %{qty: 99})
      delete = request!(:delete, base <> "/items?id=neq(any).1", [])

      assert {patch.status, delete.status, count(db, "items", "qty = 99"),
              count(db, "items", "true")} ==
               {400, 400, 0, 3}
    end

    test "on an embedded resource", %{base: base} do
      requests =
        for filter <- ["tags.id=eq(bogus).1", "tags.label=is.bogus", "tags.or=(id.eq(bogus).1)"],
            select <- ["id,tags(id)", "id,tags!inner(id)", "id,...tags(label)"] do
          {"#{select} #{filter}", get!(base, "/items?select=#{select}&" <> filter)}
        end

      assert not_answered(requests) == []
    end

    test "on a PATCH and a DELETE is answered, and changes nothing", %{base: base, db: db} do
      requests =
        for filter <- @bad_filters,
            {label, method, opts} <- [
              {"PATCH", :patch, [json: %{qty: 99}]},
              {"PATCH representation", :patch,
               [json: %{qty: 99}, headers: [{"prefer", "return=representation"}]]},
              {"DELETE", :delete, []}
            ] do
          {"#{label} #{filter}", request!(method, base <> "/items?" <> filter, opts)}
        end

      offenders = not_answered(requests)
      changed = count(db, "items", "qty = 99")
      left = count(db, "items", "true")

      assert {offenders, changed, left} == {[], 0, 3}
    end

    test "on a call returning SETOF relation, GET and POST", %{base: base} do
      requests =
        for filter <- @bad_filters,
            {label, resp} <- [
              {"GET", get!(base, "/rpc/list_items?" <> filter)},
              {"POST", request!(:post, base <> "/rpc/list_items?" <> filter, json: %{})}
            ] do
          {"#{label} rpc #{filter}", resp}
        end

      assert not_answered(requests) == []
    end

    test "a quantified value that is not an array is PostgreSQL's error", %{base: base} do
      assert_envelope(get!(base, "/items?id=eq(any).1"), 400, "22P02")

      assert ids!(get!(base, "/items", params: [select: "id", name: "like(all).{}", order: "id"])) ==
               [1, 2, 3]
    end
  end

  describe "a filter on a computed field" do
    test "of each type compares in that type", %{base: base} do
      assert ids!(get!(base, "/people?select=id&adult=is.true")) == [1]
      assert ids!(get!(base, "/people?select=id&adult=eq.false")) == [2]
      assert ids!(get!(base, "/people", params: [select: "id", nicks: "cs.{AL}"])) == [1]
      assert ids!(get!(base, "/people?select=id&born_on=lt.2000-01-01")) == [1]

      assert ids!(
               get!(base, "/people", params: [select: "id", age: "eq(any).{11,36}", order: "id"])
             ) == [1, 2]

      assert ids!(get!(base, "/people?select=id&age=not.gt.18")) == [2]
      assert ids!(get!(base, "/people?select=id&or=(age.gt.18,id.eq.2)&order=age.desc")) == [1, 2]
    end

    test "narrows a PATCH and a DELETE to the rows it names", %{base: base, db: db} do
      resp =
        request!(:patch, base <> "/people?age=gt.18",
          json: %{nick: "old"},
          headers: [{"prefer", "return=representation"}]
        )

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert [%{"id" => 1, "nick" => "old"}] = decode!(resp.body)
      assert count(db, "people", "nick = 'old'") == 1

      resp = request!(:delete, base <> "/people?age=lt.18", [])
      assert resp.status == 204, "got #{resp.status}: #{resp.body}"
      assert count(db, "people", "true") == 1
    end

    test "a value that is not of the field's type is PostgreSQL's error", %{base: base} do
      assert_envelope(get!(base, "/people?age=gt.abc"), 400, "22P02")
      assert_envelope(get!(base, "/people?born_on=eq.notadate"), 400, "22007")
    end
  end

  describe "bytes that are not UTF-8, with no auth configured" do
    test "in request headers that are read", %{port: port} do
      for header <- [
            <<"prefer: handling=strict, caf", 0xE9>>,
            <<"prefer: caf", 0xE9>>,
            <<"accept-profile: caf", 0xE9>>,
            <<"accept: text/caf", 0xE9>>,
            <<"range: caf", 0xE9>>,
            <<"range: 0-caf", 0xE9>>,
            <<"range-unit: caf", 0xE9>>,
            <<"origin: http://caf", 0xE9, ".example">>,
            <<"x-request-id: caf", 0xE9>>,
            <<"authorization: Bearer caf", 0xE9>>,
            <<"cookie: who=caf", 0xE9>>
          ] do
        response =
          raw_request(port, [
            "GET /items?id=eq.1 HTTP/1.1",
            "host: 127.0.0.1",
            "connection: close",
            header
          ])

        assert_raw_answered(response, inspect(header))
      end
    end

    test "in the headers of a write", %{port: port} do
      body = ~s({"id": 50, "name": "x"})

      for header <- [
            <<"content-type: application/js", 0xE9>>,
            <<"content-profile: caf", 0xE9>>,
            <<"prefer: return=representation, caf", 0xE9>>,
            <<"prefer: handling=strict, max-affected=caf", 0xE9>>
          ] do
        response =
          raw_request(
            port,
            [
              "POST /items HTTP/1.1",
              "host: 127.0.0.1",
              "connection: close",
              "content-length: #{byte_size(body)}",
              header
            ],
            body
          )

        assert_raw_answered(response, inspect(header))
      end
    end

    test "in the path of every method", %{base: base} do
      for method <- [:get, :head, :post, :patch, :put, :delete, :options],
          path <- ["/caf%E9", "/rpc/caf%E9", "/%ff/%fe", "/items%00", "/rpc/echo%00"] do
        resp =
          request!(method, base <> path,
            body: "{}",
            headers: [{"content-type", "application/json"}]
          )

        assert resp.status in 400..499,
               "#{method} #{path}: got #{resp.status}: #{inspect(resp.body)}"
      end
    end

    test "in the body of a call", %{base: base} do
      for {content_type, body} <- [
            {"application/json", <<"{\"a\": \"caf", 0xE9, "\"}">>},
            {"application/x-www-form-urlencoded", <<"a=caf", 0xE9>>},
            {"application/x-www-form-urlencoded", "a=caf%E9"},
            {"text/plain", <<"caf", 0xE9>>},
            {"text/xml", <<"<a>caf", 0xE9, "</a>">>},
            {"application/octet-stream", <<"caf", 0xE9>>},
            {"text/csv", <<"a\ncaf", 0xE9>>}
          ] do
        resp =
          request!(:post, base <> "/rpc/echo",
            body: body,
            headers: [{"content-type", content_type}]
          )

        assert_answered(resp, "#{content_type} #{inspect(body)}")
      end
    end

    test "in the body of a write", %{base: base, db: db} do
      for {content_type, body} <- [
            {"application/json", <<"{\"id\": 50, \"name\": \"caf", 0xE9, "\"}">>},
            {"application/json", <<"{\"id\": 50, \"caf", 0xE9, "\": 1}">>},
            {"application/x-www-form-urlencoded", "id=50&name=caf%E9"},
            {"application/x-www-form-urlencoded", <<"id=50&caf", 0xE9, "=1">>},
            {"application/x-www-form-urlencoded", "id=50&caf%E9=1"}
          ] do
        resp =
          request!(:post, base <> "/items", body: body, headers: [{"content-type", content_type}])

        assert_answered(resp, "#{content_type} #{inspect(body)}")
      end

      assert count(db, "items", "id = 50") == 0
    end

    test "a NUL in a JSON string is PostgreSQL's error, with an envelope", %{base: base, db: db} do
      resp = request!(:post, base <> "/items", json: %{id: 50, name: "a\u0000b"})
      assert_answered(resp, "POST NUL")
      assert resp.status == 400

      resp = request!(:post, base <> "/rpc/echo", json: %{a: "a\u0000b"})
      assert_answered(resp, "rpc NUL")
      assert count(db, "items", "id = 50") == 0
    end
  end

  describe "a body that is JSON but not rows" do
    test "an array of anything but objects is refused on PATCH and PUT too", %{base: base, db: db} do
      for {method, path} <- [
            {:patch, "/items?id=eq.1"},
            {:put, "/items?id=eq.1"},
            {:post, "/items"}
          ],
          body <- ["[1, 2]", "[1]", ~s(["a"]), "[[]]", "[null]", ~s([{"id": 1}, 2])] do
        resp =
          request!(method, base <> path,
            body: body,
            headers: [{"content-type", "application/json"}]
          )

        assert resp.status == 400, "#{method} #{body}: got #{resp.status}: #{resp.body}"
        assert decode!(resp.body)["code"] == "PGRST102"
      end

      assert count(db, "items", "true") == 3
    end

    test "a scalar is no rows at all", %{base: base, db: db} do
      # `payloadAttributes` (`Payload.hs`): an array of objects, an object, and
      # `_ -> Just emptyPJArray` — "truncate everything else to an empty array".
      # A body of `null`, `1` or `"a"` is a valid JSON document that holds no
      # rows: the insert runs and inserts nothing.
      for body <- ["null", "1", ~s("a"), "true"] do
        resp =
          request!(:post, base <> "/items",
            body: body,
            headers: [{"content-type", "application/json"}]
          )

        assert resp.status == 201, "#{body}: got #{resp.status}: #{resp.body}"
      end

      assert count(db, "items", "true") == 3
    end

    test "and a PATCH of one changes nothing", %{base: base, db: db} do
      resp =
        request!(:patch, base <> "/items?id=eq.1",
          body: "null",
          headers: [{"content-type", "application/json"}]
        )

      assert resp.status == 204, "got #{resp.status}: #{resp.body}"
      assert count(db, "items", "id = 1 AND name = 'one' AND qty = 10") == 1
    end

    test "an empty body and a body that is not JSON are still refused", %{base: base} do
      for body <- ["", "nul", "{"] do
        resp =
          request!(:post, base <> "/items",
            body: body,
            headers: [{"content-type", "application/json"}]
          )

        assert resp.status == 400, "#{inspect(body)}: got #{resp.status}: #{resp.body}"
        assert decode!(resp.body)["code"] == "PGRST102"
      end
    end
  end

  describe "the status a function asks for" do
    # `decodeGucStatus`: `toEnum . fst <$> decimal` — any code the header can
    # carry. A status Plug has no reason phrase for is still a status.
    @tag skip:
           "by design: a status the server cannot send is refused before the commit (PGRST112), not sent"
    test "is the response's, registered or not, and the call is not lost", %{base: base, db: db} do
      for code <- [201, 299, 420, 599] do
        resp = request!(:post, base <> "/rpc/write_then_status", json: %{code: code})

        assert resp.status == code, "#{code}: got #{resp.status}: #{inspect(resp.body)}"
        assert resp.body == Integer.to_string(code)
      end

      assert count(db, "journal", "true") == 4
    end

    @tag skip:
           "by design: a status the server has no reason phrase for cannot be sent; the raise keeps " <>
             "its envelope and is answered as a 500 (request_errors_test.exs)"
    test "raised as PT<nnn> is the response's, registered or not", %{base: base} do
      for code <- ["402", "299", "420", "599"] do
        resp = request!(:post, base <> "/rpc/raise_pt", json: %{code: code})

        assert resp.status == String.to_integer(code),
               "PT#{code}: got #{resp.status}: #{inspect(resp.body)}"

        assert %{"message" => "custom status", "details" => "d", "hint" => "h"} =
                 decode!(resp.body)
      end
    end
  end

  describe "Content-Location" do
    test "is not sent for a call", %{base: base} do
      # only the `WrappedReadPlan` arm of `actionResponse` builds one
      resp = get!(base, "/rpc/list_items?id=eq.1")

      assert resp.status == 200
      assert resp.headers["content-location"] in [nil, []]
    end

    test "survives keys and values made of reserved characters", %{base: base} do
      for {query, canonical} <- [
            {"id=eq.1&id=eq.1", "id=eq.1,eq.1"},
            {"select=id&name=eq.%26%3D%3F%23", "name=eq.%26%3D%3F%23&select=id"},
            {"select=id&name=eq.%25", "name=eq.%25&select=id"},
            {"select=id&name=eq.", "name=eq.&select=id"},
            {"select=id&name=eq.%E2%82%AC", "name=eq.%E2%82%AC&select=id"},
            {"select=id&name=in.(%22a,b%22,c)", "name=in.%28%22a%2Cb%22%2Cc%29&select=id"}
          ] do
        resp = get!(base, "/items?" <> query)

        assert resp.status == 200, "#{query} got #{resp.status}: #{resp.body}"
        assert resp.headers["content-location"] == ["/items?" <> canonical]
      end
    end

    test "is on a HEAD as well", %{base: base} do
      resp = request!(:head, base <> "/items?select=id&id=eq.1", [])

      assert resp.status == 200
      assert resp.headers["content-location"] == ["/items?id=eq.1&select=id"]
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
