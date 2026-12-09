defmodule Bier.Adversary.RpcTest do
  @moduledoc """
  Adversarial tests for calls, changed in 4f22e51..a24779f (#175, #176, #183):
  how arguments are bound, overload resolution, the call's transaction, and
  what a routine leaves in `response.headers` / `response.status`.

  Expected values are PostgREST v16.6's: `findProc` and `callPlan`
  (`Plan.hs`), `callPlanToQuery` (`Query/QueryBuilder.hs`, which hands a JSON
  body to `json_to_record` through `fromJsonBodyF`), `actionResponse` for
  `CallReadPlan`, `overrideStatusHeaders`, `addHeadersIfNotIncluded` and
  `decodeGucStatus` (`Response.hs`), the `is_required` column of the routines
  query (`SchemaCache.hs`) — and PostgreSQL's rules for `json_to_record`.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "adv_rpc"

  setup_all do
    base = Bier.ConformanceServer.base_opts()

    conn_opts =
      base
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    db = start_supervised!({Postgrex, conn_opts})

    headers = ~s([{"X-One": "1"}, {"Cache-Control": "no-store"}])

    # A function of each return kind that sets a status and two headers.
    guc_body = fn returns, body ->
      """
      CREATE FUNCTION #{@schema}.#{returns} LANGUAGE plpgsql STABLE AS $$
      BEGIN
        PERFORM set_config('response.headers', '#{headers}', true);
        PERFORM set_config('response.status', '202', true);
        #{body}
      END $$
      """
    end

    for sql <- [
          "DROP SCHEMA IF EXISTS #{@schema} CASCADE",
          "CREATE SCHEMA #{@schema}",
          "CREATE TABLE #{@schema}.items (id int PRIMARY KEY, name text)",
          "INSERT INTO #{@schema}.items VALUES (1, 'one'), (2, 'two'), (3, 'three')",
          "CREATE TABLE #{@schema}.journal (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, note text)",
          "CREATE TYPE #{@schema}.pair AS (x int, y text)",
          "CREATE TYPE #{@schema}.bag AS (tags text[], n int)",

          # ---- arguments ---------------------------------------------------
          """
          CREATE FUNCTION #{@schema}.sum_ids(ids int[]) RETURNS int LANGUAGE sql IMMUTABLE AS
          $$ SELECT coalesce(sum(i), 0)::int FROM unnest(ids) i $$
          """,
          """
          CREATE FUNCTION #{@schema}.null_count(a text[]) RETURNS int LANGUAGE sql IMMUTABLE AS
          $$ SELECT count(*)::int FROM unnest(a) e WHERE e IS NULL $$
          """,
          """
          CREATE FUNCTION #{@schema}.dims(m int[]) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT array_dims(m) $$
          """,
          """
          CREATE FUNCTION #{@schema}.pairs_y(ps #{@schema}.pair[]) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT string_agg((p).y, ',' ORDER BY (p).x) FROM unnest(ps) p $$
          """,
          """
          CREATE FUNCTION #{@schema}.bag_desc(b #{@schema}.bag) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT array_to_string((b).tags, ',') || ':' || (b).n $$
          """,
          """
          CREATE FUNCTION #{@schema}.bag_desc2(b #{@schema}.bag, sep text) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT array_to_string((b).tags, ',') || sep || (b).n $$
          """,
          """
          CREATE FUNCTION #{@schema}.describe_jsonb(data jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE AS
          $$ SELECT jsonb_build_object('sql_null', data IS NULL, 'type', jsonb_typeof(data), 'value', data) $$
          """,
          "CREATE FUNCTION #{@schema}.json_text(data json) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT data::text $$",
          "CREATE FUNCTION #{@schema}.num_text(n numeric) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT n::text $$",
          "CREATE FUNCTION #{@schema}.big_text(n bigint) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT n::text $$",
          "CREATE FUNCTION #{@schema}.text_len(t text) RETURNS int LANGUAGE sql IMMUTABLE STRICT AS $$ SELECT length(t) $$",
          "CREATE FUNCTION #{@schema}.text_echo(t text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT t $$",
          """
          CREATE FUNCTION #{@schema}.items_from(start int) RETURNS SETOF #{@schema}.items
          LANGUAGE sql STABLE AS $$ SELECT * FROM #{@schema}.items WHERE id >= start $$
          """,
          "CREATE DOMAIN #{@schema}.jdoc AS jsonb",
          """
          CREATE FUNCTION #{@schema}.describe_jdoc(data #{@schema}.jdoc) RETURNS jsonb LANGUAGE sql IMMUTABLE AS
          $$ SELECT jsonb_build_object('type', jsonb_typeof(data::jsonb), 'value', data::jsonb) $$
          """,
          "CREATE FUNCTION #{@schema}.poly_type(x anyelement) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT pg_typeof(x)::text $$",
          """
          CREATE FUNCTION #{@schema}.join_all(sep text DEFAULT '-', VARIADIC parts text[] DEFAULT '{}')
          RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT array_to_string(parts, sep, '∅') $$
          """,
          """
          CREATE FUNCTION #{@schema}.must_have(VARIADIC parts text[]) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT array_to_string(parts, '+') $$
          """,
          """
          CREATE FUNCTION #{@schema}.plus_all(VARIADIC v int[]) RETURNS int LANGUAGE sql IMMUTABLE AS
          $$ SELECT coalesce(sum(i), 0)::int FROM unnest(v) i $$
          """,
          """
          CREATE FUNCTION #{@schema}.json_all(VARIADIC v jsonb[]) RETURNS jsonb LANGUAGE sql IMMUTABLE AS
          $$ SELECT to_jsonb(v) $$
          """,
          ~s|CREATE FUNCTION #{@schema}.odd_args("My Arg" int, "größe" int DEFAULT 10, "select" int DEFAULT 100) | <>
            ~s|RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT "My Arg" + "größe" + "select" $$|,

          # ---- overloads ---------------------------------------------------
          "CREATE FUNCTION #{@schema}.ov_name(a int) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'a' $$",
          "CREATE FUNCTION #{@schema}.ov_name(b text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'b' $$",
          "CREATE FUNCTION #{@schema}.ov_type(a int) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'int' $$",
          "CREATE FUNCTION #{@schema}.ov_type(a text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'text' $$",
          "CREATE FUNCTION #{@schema}.ov_none() RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'none' $$",
          "CREATE FUNCTION #{@schema}.ov_none(a int DEFAULT 1) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'default' $$",
          "CREATE FUNCTION #{@schema}.ov_body(json) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'body:' || $1::text $$",
          "CREATE FUNCTION #{@schema}.ov_body(a int) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'named' $$",
          "CREATE FUNCTION #{@schema}.ov_raw(text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'text:' || $1 $$",
          "CREATE FUNCTION #{@schema}.ov_raw(json) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'json:' || $1::text $$",
          "CREATE FUNCTION #{@schema}.ov_raw(bytea) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'bytea:' || length($1) $$",
          "CREATE FUNCTION #{@schema}.ov_two(a int, b int) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'ab' $$",
          "CREATE FUNCTION #{@schema}.ov_two(a int, c text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'ac' $$",
          "CREATE FUNCTION #{@schema}.no_args() RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'ran' $$",

          # ---- transactions ------------------------------------------------
          """
          CREATE FUNCTION #{@schema}.note(what text) RETURNS int LANGUAGE sql VOLATILE AS
          $$ INSERT INTO #{@schema}.journal (note) VALUES (what) RETURNING id $$
          """,
          """
          CREATE FUNCTION #{@schema}.note_void(what text) RETURNS void LANGUAGE sql VOLATILE AS
          $$ INSERT INTO #{@schema}.journal (note) VALUES (what) $$
          """,
          # declared STABLE, writes through a VOLATILE function
          """
          CREATE FUNCTION #{@schema}.sneaky(what text) RETURNS int LANGUAGE plpgsql STABLE AS
          $$ BEGIN RETURN #{@schema}.note(what); END $$
          """,
          # VOLATILE, and reads only
          """
          CREATE FUNCTION #{@schema}.volatile_read() RETURNS int LANGUAGE sql VOLATILE AS
          $$ SELECT count(*)::int FROM #{@schema}.items $$
          """,
          """
          CREATE FUNCTION #{@schema}.note_then_fail(what text) RETURNS int LANGUAGE plpgsql VOLATILE AS $$
          BEGIN
            INSERT INTO #{@schema}.journal (note) VALUES (what);
            RAISE EXCEPTION 'no' USING ERRCODE = 'PT409';
          END $$
          """,

          # ---- response.headers / response.status, per return kind ---------
          guc_body.("g_void() RETURNS void", "RETURN;"),
          guc_body.("g_scalar() RETURNS int", "RETURN 7;"),
          guc_body.(
            "g_composite() RETURNS #{@schema}.pair",
            "RETURN ROW(1, 'one')::#{@schema}.pair;"
          ),
          guc_body.(
            "g_setof_scalar() RETURNS SETOF int",
            "RETURN QUERY SELECT generate_series(1, 2);"
          ),
          guc_body.(
            "g_table() RETURNS TABLE (a int, b text)",
            "RETURN QUERY SELECT 1, 'x'::text UNION ALL SELECT 2, 'y'::text;"
          ),
          guc_body.(
            "g_setof_rel() RETURNS SETOF #{@schema}.items",
            "RETURN QUERY SELECT * FROM #{@schema}.items ORDER BY id;"
          ),
          """
          CREATE FUNCTION #{@schema}.set_headers(h text) RETURNS text LANGUAGE plpgsql STABLE AS $$
          BEGIN
            PERFORM set_config('response.headers', h, true);
            RETURN 'payload';
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.set_status(s text) RETURNS text LANGUAGE plpgsql STABLE AS $$
          BEGIN
            PERFORM set_config('response.status', s, true);
            RETURN 'payload';
          END $$
          """,

          # ---- calls follow-ups (#191, #193, #196) ----
          "CREATE FUNCTION #{@schema}.ov_empty() RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'none' $$",
          "CREATE FUNCTION #{@schema}.ov_empty(json) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'body:' || $1::text $$",
          "CREATE FUNCTION #{@schema}.bag_n(#{@schema}.bag) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT ($1).n $$",
          "CREATE FUNCTION #{@schema}.label(i #{@schema}.items) RETURNS text LANGUAGE sql STABLE AS $$ SELECT 'item ' || (i).name $$",
          "CREATE FUNCTION #{@schema}.label(prefix text, n int) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT prefix || n $$",
          "CREATE FUNCTION #{@schema}.score(r #{@schema}.items) RETURNS int LANGUAGE sql STABLE AS $$ SELECT (r).id * 10 $$",
          "CREATE FUNCTION #{@schema}.score(r int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT r $$",
          """
          CREATE FUNCTION #{@schema}.note_items(what text) RETURNS SETOF #{@schema}.items
          LANGUAGE plpgsql VOLATILE AS $$
          BEGIN
            INSERT INTO #{@schema}.journal (note) VALUES (what);
            RETURN QUERY SELECT * FROM #{@schema}.items ORDER BY id;
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.h_setof_rel() RETURNS SETOF #{@schema}.items
          LANGUAGE plpgsql STABLE AS $$
          BEGIN
            PERFORM set_config('response.headers', '[{"X-One": "1"}]', true);
            RETURN QUERY SELECT * FROM #{@schema}.items ORDER BY id;
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.raise_headers(h text) RETURNS void LANGUAGE plpgsql STABLE AS $$
          BEGIN
            RAISE sqlstate 'PGRST' USING
              message = '{"code":"X1","message":"m"}',
              detail = format('{"status":418,"headers":%s}', h);
          END $$
          """
        ] do
      Postgrex.query!(db, sql, [])
    end

    {pid, base_url} = start_instance(base, db_tx_end: :commit)
    {rb_pid, rb_url} = start_instance(base, db_tx_end: :rollback)

    on_exit(fn ->
      for instance <- [pid, rb_pid], Process.alive?(instance), do: stop_instance(instance)
      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{base: base_url, rollback: rb_url, db: db}
  end

  setup %{db: db} do
    Postgrex.query!(db, "TRUNCATE #{@schema}.journal RESTART IDENTITY", [])
    :ok
  end

  defp start_instance(base, overrides) do
    port = TestPorts.free_port()

    opts =
      base
      |> Keyword.merge(
        name: :"adv_rpc_#{System.unique_integer([:positive])}",
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: [@schema]
      )
      |> Keyword.merge(overrides)

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)
    {pid, "http://127.0.0.1:#{port}"}
  end

  defp request!(method, url, opts \\ []) do
    Req.request!([method: method, url: url, retry: false, decode_body: false] ++ opts)
  end

  defp call!(base, function, args, headers \\ []) do
    request!(:post, base <> "/rpc/" <> function, json: args, headers: headers)
  end

  # A JSON body sent byte for byte.
  defp call_raw!(base, function, body, content_type \\ "application/json") do
    request!(:post, base <> "/rpc/" <> function,
      body: body,
      headers: [{"content-type", content_type}]
    )
  end

  defp get!(base, path, headers \\ []), do: request!(:get, base <> path, headers: headers)

  defp json(resp), do: Bier.json_library().decode!(resp.body)

  defp ok!(resp) do
    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    json(resp)
  end

  defp error!(resp, status, code) do
    assert resp.status == status, "got #{resp.status}: #{resp.body}"
    assert json(resp)["code"] == code
    resp
  end

  defp notes(db) do
    Postgrex.query!(db, "SELECT note FROM #{@schema}.journal ORDER BY id", []).rows
    |> List.flatten()
  end

  describe "a JSON array argument" do
    test "may hold nulls, and the string \"null\" is not one", %{base: base} do
      assert ok!(call!(base, "sum_ids", %{ids: [1, nil, 3]})) == 4
      assert ok!(call!(base, "null_count", %{a: ["x", nil, "null", "NULL"]})) == 1
    end

    test "may nest, and a ragged nesting is PostgreSQL's error", %{base: base} do
      assert ok!(call!(base, "dims", %{m: [[[1], [2]], [[3], [4]]]})) == "[1:2][1:2][1:1]"

      resp = call!(base, "dims", %{m: [[1, 2], [3]]})
      assert resp.status == 400, "got #{resp.status}: #{resp.body}"
      assert %{"code" => _} = json(resp)
    end

    test "of objects becomes an array of composites", %{base: base} do
      assert ok!(call!(base, "pairs_y", %{ps: [%{x: 2, y: "b"}, %{x: 1, y: "a"}]})) == "a,b"
      assert ok!(call!(base, "pairs_y", %{ps: []})) == nil
    end

    test "inside an object becomes an array field of a composite", %{base: base} do
      assert ok!(call!(base, "bag_desc2", %{b: %{tags: ["x", "y"], n: 2}, sep: ":"})) == "x,y:2"
      assert ok!(call!(base, "bag_desc2", %{b: %{tags: [], n: nil}, sep: ":"})) == nil
    end

    test "a routine whose only parameter is a named composite can be called", %{base: base} do
      # A routine whose ONE parameter is a named composite is callable: the
      # routines query (`SchemaCache.hs`, `funcsSqlQuery`) drops a routine only
      # for an UNNAMED parameter that is not json, jsonb, text, xml or bytea
      # (`callable`).
      assert ok!(call!(base, "bag_desc", %{b: %{tags: ["x", "y"], n: 2}})) == "x,y:2"
    end

    test "for a parameter that is not an array is the JSON text", %{base: base} do
      # json_to_record: "the ordinary text representation of the JSON value is
      # fed to the input conversion function"
      assert ok!(call_raw!(base, "text_echo", ~s({"t": [1, "two"]}))) == ~s([1, "two"])
    end
  end

  describe "a json or jsonb parameter" do
    test "given JSON null is SQL NULL", %{base: base} do
      # json_populate_record: "A JSON null value is converted to an SQL null in
      # all cases."
      assert ok!(call!(base, "describe_jsonb", %{data: nil})) ==
               %{"sql_null" => true, "type" => nil, "value" => nil}

      assert ok!(call!(base, "text_len", %{t: nil})) == nil
    end

    test "keeps a null nested inside it", %{base: base} do
      assert ok!(call!(base, "describe_jsonb", %{data: %{a: nil, b: [nil]}})) ==
               %{"sql_null" => false, "type" => "object", "value" => %{"a" => nil, "b" => [nil]}}
    end

    test "of type json receives the value as it was written", %{base: base} do
      # "If the output column is of type json or jsonb, the JSON value is just
      # reproduced exactly" — and `json` stores text: key order, spacing and
      # the spelling of a number are the client's.
      assert ok!(call_raw!(base, "json_text", ~s({"data": {"b": 1, "a": 2}}))) ==
               ~s({"b": 1, "a": 2})

      assert ok!(call_raw!(base, "json_text", ~s({"data": 1.50}))) == "1.50"

      assert ok!(call_raw!(base, "json_text", ~s({"data": {"k": 1, "k": 2}}))) ==
               ~s({"k": 1, "k": 2})
    end

    test "whose type is a domain over jsonb receives a string as a JSON string", %{base: base} do
      assert ok!(call!(base, "describe_jdoc", %{data: "hello"})) ==
               %{"type" => "string", "value" => "hello"}

      assert ok!(call!(base, "describe_jdoc", %{data: "123"})) ==
               %{"type" => "string", "value" => "123"}
    end
  end

  describe "a call with a JSON body and a query string" do
    test "a key written twice is read with its last value", %{base: base} do
      assert ok!(call_raw!(base, "text_echo", ~s({"t": "a", "t": "b"}))) == "b"
    end

    test "the body and the filters are bound together", %{base: base} do
      resp =
        request!(:post, base <> "/rpc/items_from?id=gt.1&select=id&order=id",
          body: ~s({"start": 1}),
          headers: [{"content-type", "application/json"}]
        )

      assert ok!(resp) == [%{"id" => 2}, %{"id" => 3}]
    end
  end

  describe "a routine whose only parameter is a composite" do
    test "is listed and callable when the parameter is named, and neither when it is not",
         %{base: base} do
      # `funcsSqlQuery`, `callable`: one unnamed argument must be bytea, json,
      # jsonb, text or xml.
      paths = json(get!(base, "/"))["paths"]

      assert Map.has_key?(paths, "/rpc/bag_desc")
      refute Map.has_key?(paths, "/rpc/bag_n")
      error!(call!(base, "bag_n", %{}), 404, "PGRST202")
    end

    test "a computed field is a routine too, beside a routine of the same name", %{base: base} do
      assert ok!(get!(base, "/items?select=id,label&id=eq.1")) ==
               [%{"id" => 1, "label" => "item one"}]

      assert ok!(call!(base, "label", %{i: %{id: 1, name: "one"}})) == "item one"
      assert ok!(call!(base, "label", %{prefix: "p", n: 1})) == "p1"
    end

    test "sharing its argument name with another overload is ambiguous", %{base: base} do
      # `matchesParams` compares names, not types.
      error!(call!(base, "score", %{r: 5}), 300, "PGRST203")

      assert ok!(get!(base, "/items?select=id,score&id=eq.2")) == [%{"id" => 2, "score" => 20}]
    end
  end

  describe "a JSON number argument" do
    test "reaches a numeric parameter with every digit it was sent with", %{base: base} do
      raw = ~s({"n": 12345678901234567890.123456789})
      assert ok!(call_raw!(base, "num_text", raw)) == "12345678901234567890.123456789"

      assert ok!(call_raw!(base, "num_text", ~s({"n": 0.10}))) == "0.10"
      assert ok!(call_raw!(base, "num_text", ~s({"n": 1e3}))) == "1000"
    end

    test "reaches a bigint parameter exactly", %{base: base} do
      assert ok!(call_raw!(base, "big_text", ~s({"n": 9007199254740993}))) == "9007199254740993"
    end

    test "that no float can hold is still a JSON number", %{base: base} do
      assert ok!(call_raw!(base, "text_echo", ~s({"t": 1e400}))) == "1e400"
    end

    test "in an array body is read from the first element, as written", %{base: base} do
      assert ok!(call_raw!(base, "num_text", ~s([{"n": 0.10}, {"n": 2}]))) == "0.10"
    end

    test "for a parameter of a polymorphic type is PostgreSQL's error", %{base: base} do
      # The argument is read through `json_to_record … AS _("x" anyelement)`,
      # as upstream's `callPlanToQuery` reads it, and a column definition list
      # takes no pseudo-type.
      error!(call_raw!(base, "poly_type", ~s({"x": "a"})), 400, "42P16")
    end
  end

  describe "a variadic parameter" do
    # PostgreSQL only takes a named VARIADIC argument when every parameter
    # before it is given too (`func_get_detail`: "We disallow VARIADIC with
    # named arguments unless the last argument … actually matched the variadic
    # parameter"), so `sep` is always passed beside `parts` here.
    test "beside a parameter with a default, by GET", %{base: base} do
      assert ok!(get!(base, "/rpc/join_all?sep=_&parts=a&parts=b")) == "a_b"
      assert ok!(get!(base, "/rpc/join_all?parts=a&sep=_")) == "a"
      assert ok!(get!(base, "/rpc/join_all")) == ""
    end

    test "beside a parameter with a default, by POST", %{base: base} do
      assert ok!(call!(base, "join_all", %{sep: "-", parts: ["a", "b"]})) == "a-b"
      assert ok!(call!(base, "join_all", %{sep: "/", parts: ["a", nil, "c"]})) == "a/∅/c"
      assert ok!(call!(base, "join_all", %{sep: "/", parts: []})) == ""
      assert ok!(call!(base, "join_all", %{})) == ""
    end

    test "of integers takes a null element", %{base: base} do
      assert ok!(call!(base, "plus_all", %{v: [1, nil, 3]})) == 4
    end

    test "given a JSON value that is not an array is PostgreSQL's error", %{base: base} do
      # `json_to_record … AS _(v integer[])`: "expected JSON array". A string is
      # read by the array type's input function, so its own literal still works.
      error!(call!(base, "plus_all", %{v: 5}), 400, "22P02")
      assert ok!(call!(base, "must_have", %{parts: "{a,b}"})) == "a+b"
      error!(call!(base, "must_have", %{parts: "a"}), 400, "22P02")
    end

    test "given JSON null is a NULL array", %{base: base} do
      # json_to_record: "A JSON null value is converted to an SQL null in all
      # cases" — the VARIADIC argument is a NULL array, not an array of one NULL.
      assert ok!(call!(base, "join_all", %{sep: "-", parts: nil})) == nil
    end

    test "of jsonb takes each element as the JSON value it is", %{base: base} do
      # `json_to_record … AS _(v jsonb[])`: array elements "converted … by
      # recursive application of these rules", and a jsonb element is
      # "reproduced exactly" — the string "x" is the JSON string "x".
      assert ok!(call!(base, "json_all", %{v: ["x", 1, %{a: 1}, "2"]})) == [
               "x",
               1,
               %{"a" => 1},
               "2"
             ]
    end

    test "with no default is required", %{base: base} do
      # `SchemaCache.hs`: `idx <= (pronargs - pronargdefaults) -- is_required`,
      # variadic or not; `matchesParams` then needs the argument.
      error!(get!(base, "/rpc/must_have"), 404, "PGRST202")
      error!(call!(base, "must_have", %{}), 404, "PGRST202")
      assert ok!(get!(base, "/rpc/must_have?parts=a&parts=b")) == "a+b"
    end
  end

  describe "parameter names that need quoting" do
    test "a space, a capital, a non-ASCII letter and a reserved word", %{base: base} do
      assert ok!(call!(base, "odd_args", %{"My Arg" => 1})) == 111
      assert ok!(call!(base, "odd_args", %{"My Arg" => 1, "größe" => 2, "select" => 3})) == 6

      assert ok!(
               request!(:get, base <> "/rpc/odd_args", params: [{"My Arg", "1"}, {"größe", "2"}])
             ) ==
               103
    end
  end

  describe "overloads" do
    test "told apart by the name of the argument", %{base: base} do
      assert ok!(call!(base, "ov_name", %{a: 1})) == "a"
      assert ok!(call!(base, "ov_name", %{b: 1})) == "b"
      assert ok!(get!(base, "/rpc/ov_name?b=1")) == "b"
      error!(call!(base, "ov_name", %{}), 404, "PGRST202")
      error!(call!(base, "ov_name", %{a: 1, b: 1}), 404, "PGRST202")
    end

    test "that differ only in a type are ambiguous", %{base: base} do
      error!(call!(base, "ov_type", %{a: 1}), 300, "PGRST203")
      error!(get!(base, "/rpc/ov_type?a=1"), 300, "PGRST203")
      assert request!(:head, base <> "/rpc/ov_type?a=1").status == 300
    end

    test "no arguments against one with a default is ambiguous", %{base: base} do
      error!(get!(base, "/rpc/ov_none"), 300, "PGRST203")
      error!(call!(base, "ov_none", %{}), 300, "PGRST203")
      assert ok!(get!(base, "/rpc/ov_none?a=5")) == "default"
    end

    test "a named match comes before the one that takes the whole body", %{base: base} do
      assert ok!(call!(base, "ov_body", %{a: 1})) == "named"
      assert ok!(call_raw!(base, "ov_body", ~s({"z": 1}))) == ~s(body:{"z": 1})
      assert ok!(call_raw!(base, "ov_body", "[1, 2]")) == "body:[1, 2]"
    end

    test "keys that fit no named overload fall through to the one that takes the whole body",
         %{base: base} do
      # `matchesParams` compares the whole key set: `ov_body(a)` does not match
      # {a, z} and `ov_empty()` does not match {k}, so `findProc` falls back.
      assert ok!(call_raw!(base, "ov_body", ~s({"a": 1, "z": 2}))) == ~s(body:{"a": 1, "z": 2})
      assert ok!(call_raw!(base, "ov_empty", ~s({"k": 1}))) == ~s(body:{"k": 1})

      # A named match still comes first, and a GET never binds a body.
      assert ok!(call_raw!(base, "ov_empty", "{}")) == "none"
      assert ok!(get!(base, "/rpc/ov_empty")) == "none"
    end

    test "the content type picks among routines that take the whole body", %{base: base} do
      assert ok!(call_raw!(base, "ov_raw", "hello", "text/plain")) == "text:hello"
      assert ok!(call_raw!(base, "ov_raw", "hello", "text/plain; charset=utf-8")) == "text:hello"
      assert ok!(call_raw!(base, "ov_raw", ~s({"k": 1}), "application/json")) == ~s(json:{"k": 1})
      assert ok!(call_raw!(base, "ov_raw", <<1, 2, 3>>, "application/octet-stream")) == "bytea:3"
      assert ok!(call_raw!(base, "ov_raw", "", "text/plain")) == "text:"

      # no routine takes XML
      error!(call_raw!(base, "ov_raw", "<a/>", "text/xml"), 404, "PGRST202")
      # ...and a GET never binds a body
      error!(get!(base, "/rpc/ov_raw"), 404, "PGRST202")
    end

    test "a required argument that is missing matches neither", %{base: base} do
      error!(call!(base, "ov_two", %{a: 1}), 404, "PGRST202")
      assert ok!(call!(base, "ov_two", %{a: 1, c: 2})) == "ac"
    end

    test "a routine without parameters does not swallow a whole-body content type", %{base: base} do
      # `matchesParams`: `null params` needs the content type not to be one of
      # octet-stream, text/plain, text/xml.
      for content_type <- ["text/plain", "text/xml", "application/octet-stream"] do
        resp = call_raw!(base, "no_args", "ignored", content_type)
        assert resp.status == 404, "#{content_type}: got #{resp.status}: #{resp.body}"
      end

      assert ok!(call_raw!(base, "no_args", "")) == "ran"
      assert ok!(get!(base, "/rpc/no_args")) == "ran"
    end

    test "bytes that are not UTF-8 in a text/plain body are PostgreSQL's error", %{base: base} do
      resp = call_raw!(base, "ov_raw", <<"caf", 0xE9>>, "text/plain")

      assert resp.status == 400, "got #{resp.status}: #{inspect(resp.body)}"
      assert %{"code" => _} = json(resp)
    end
  end

  describe "the call's transaction" do
    test "Prefer: tx= is not honored and not echoed without an override", %{
      base: base,
      rollback: rollback,
      db: db
    } do
      resp = call!(base, "note", %{what: "kept"}, [{"prefer", "tx=rollback"}])
      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.headers["preference-applied"] in [nil, []]

      resp = call!(rollback, "note", %{what: "dropped"}, [{"prefer", "tx=commit"}])
      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.headers["preference-applied"] in [nil, []]

      assert notes(db) == ["kept"]
    end

    test "db_tx_end: :rollback rolls a void call back too", %{
      rollback: rollback,
      base: base,
      db: db
    } do
      assert call!(rollback, "note_void", %{what: "dropped"}).status == 204
      assert call!(base, "note_void", %{what: "kept"}).status == 204
      assert notes(db) == ["kept"]
    end

    test "a GET of a VOLATILE routine that only reads runs", %{base: base} do
      assert ok!(get!(base, "/rpc/volatile_read")) == 3
      assert request!(:head, base <> "/rpc/volatile_read").status == 200
    end

    test "a GET or HEAD of one that writes is a 405 and writes nothing", %{base: base, db: db} do
      error!(get!(base, "/rpc/note?what=x"), 405, "25006")
      assert request!(:head, base <> "/rpc/note?what=x").status == 405
      assert request!(:get, base <> "/rpc/note_void?what=x").status == 405
      assert notes(db) == []
    end

    test "a POST to a STABLE routine that writes anyway is refused", %{base: base, db: db} do
      # `txMode`: read-only unless the routine is VOLATILE
      error!(call!(base, "sneaky", %{what: "x"}), 405, "25006")
      assert notes(db) == []
    end

    test "a routine that writes and then raises leaves nothing", %{base: base, db: db} do
      resp = call!(base, "note_then_fail", %{what: "x"})
      assert resp.status == 409, "got #{resp.status}: #{resp.body}"
      assert notes(db) == []
    end

    test "an exact count runs the routine once", %{base: base, db: db} do
      resp =
        request!(:post, base <> "/rpc/note_items?limit=0",
          json: %{what: "once"},
          headers: [{"prefer", "count=exact"}]
        )

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.headers["content-range"] == ["*/3"]
      assert notes(db) == ["once"]
    end
  end

  describe "response.headers and response.status" do
    @kinds [
      {"g_scalar", "7"},
      {"g_composite", nil},
      {"g_setof_scalar", nil},
      {"g_table", nil},
      {"g_setof_rel", nil}
    ]

    test "reach the response of every return kind, by GET and POST", %{base: base} do
      seen =
        for {function, _body} <- @kinds,
            {label, resp} <- [
              {"GET", get!(base, "/rpc/" <> function)},
              {"POST", call!(base, function, %{})}
            ] do
          {function, label, resp.status, resp.headers["x-one"], resp.headers["cache-control"]}
        end

      expected =
        for {function, _body} <- @kinds, label <- ["GET", "POST"] do
          {function, label, 202, ["1"], ["no-store"]}
        end

      assert seen == expected
    end

    test "reach the response of a HEAD, which has no body", %{base: base} do
      seen =
        for {function, _body} <- @kinds do
          resp = request!(:head, base <> "/rpc/" <> function)
          {function, resp.status, resp.headers["x-one"], resp.body}
        end

      assert seen == for({function, _body} <- @kinds, do: {function, 202, ["1"], ""})
    end

    test "reach the response of a void routine", %{base: base} do
      for resp <- [
            get!(base, "/rpc/g_void"),
            call!(base, "g_void", %{}),
            request!(:head, base <> "/rpc/g_void")
          ] do
        assert {resp.status, resp.headers["x-one"], resp.headers["cache-control"], resp.body} ==
                 {202, ["1"], ["no-store"], ""}
      end
    end

    test "reach a CSV and a singular response too", %{base: base} do
      resp =
        get!(base, "/rpc/g_setof_rel?limit=1", [{"accept", "application/vnd.pgrst.object+json"}])

      assert {resp.status, resp.headers["x-one"]} == {202, ["1"]}
      assert json(resp) == %{"id" => 1, "name" => "one"}

      resp = get!(base, "/rpc/g_table", [{"accept", "text/csv"}])
      assert {resp.status, resp.headers["x-one"]} == {202, ["1"]}
      assert resp.body == "a,b\n1,x\n2,y"
    end

    test "reach a 416 too", %{base: base} do
      exact = [{"prefer", "count=exact"}]

      resp = error!(get!(base, "/rpc/h_setof_rel?offset=5", exact), 416, "PGRST103")
      assert resp.headers["x-one"] == ["1"]

      # `overrideStatusHeaders` runs on the 416 like on any other response: a
      # status the routine set replaces it, and the body stays the range error.
      resp = get!(base, "/rpc/g_setof_rel?offset=5", exact)

      assert {resp.status, resp.headers["x-one"], resp.headers["cache-control"]} ==
               {202, ["1"], ["no-store"]}

      assert json(resp)["code"] == "PGRST103"
    end

    test "a header name is matched whatever its case", %{base: base} do
      # `addHeadersIfNotIncluded` compares `HeaderName`s, which are
      # case-insensitive.
      for name <- ["content-type", "CONTENT-TYPE", "Content-type"] do
        resp = call!(base, "set_headers", %{h: ~s([{"#{name}": "text/plain; charset=utf-8"}])})

        assert resp.status == 200
        assert resp.headers["content-type"] == ["text/plain; charset=utf-8"], name
      end
    end

    test "a routine setting Content-Length does not break the framing", %{base: base} do
      for length <- ["3", "999"] do
        resp = call!(base, "set_headers", %{h: ~s([{"Content-Length": "#{length}"}])})

        assert resp.status == 200, "got #{resp.status}"
        assert resp.body == ~s("payload"), "Content-Length: #{length} gave #{inspect(resp.body)}"
      end

      # the connection is still usable afterwards
      assert ok!(get!(base, "/rpc/no_args")) == "ran"
    end

    test "a header set twice is sent twice", %{base: base} do
      # `addHeadersIfNotIncluded newHeaders initialHeaders = filter (…) newHeaders
      # ++ initialHeaders`: every header the routine set is kept, repeats
      # included; only the response's OWN headers of those names are dropped.
      resp = call!(base, "set_headers", %{h: ~s([{"X-Multi": "a"}, {"X-Multi": "b"}])})

      assert resp.status == 200
      assert resp.headers["x-multi"] == ["a", "b"]
    end

    test "the status is the leading decimal of the setting", %{base: base} do
      # `decodeGucStatus`: `fmap (Just . toEnum . fst) . decimal` — `decimal`
      # reads the leading digits and the rest is dropped (`fst`).
      assert call!(base, "set_status", %{s: "201"}).status == 201
      assert call!(base, "set_status", %{s: "202 Accepted"}).status == 202
    end

    test "a sign or a leading space is not a decimal", %{base: base} do
      # `Data.Text.Read.decimal` reads unsigned digits and nothing before them.
      for s <- ["+202", "-202", " 202"] do
        error!(call!(base, "set_status", %{s: s}), 500, "PGRST112")
      end
    end

    test "a status that is not a number is a PGRST112, with an envelope", %{base: base} do
      error!(call!(base, "set_status", %{s: "teapot"}), 500, "PGRST112")
    end

    test "a header that cannot go on the wire is a PGRST111, in any return kind", %{base: base} do
      for bad <- [
            ~s([{"X Bad": "v"}]),
            ~s([{"X-Bad": "a\\r\\nX-Injected: 1"}]),
            ~s([{"X-Bad": 1}]),
            ~s({"X-Bad": "v"}),
            ~s([{"X-A": "1", "X-B": "2"}]),
            ~s([{"": "v"}]),
            "not json"
          ] do
        resp = call!(base, "set_headers", %{h: bad})

        assert resp.status == 500, "#{bad}: got #{resp.status}: #{resp.body}"
        assert json(resp)["code"] == "PGRST111", bad
        assert resp.headers["x-injected"] in [nil, []]
      end
    end
  end

  describe "a PGRST raise" do
    test "sends its headers, and is a PGRST121 when one cannot be sent", %{base: base} do
      resp = call!(base, "raise_headers", %{h: ~s({"X-Ok": "1"})})
      assert {resp.status, resp.headers["x-ok"], json(resp)["code"]} == {418, ["1"], "X1"}

      for bad <- [~s({"X-Bad": "a\\r\\nX-Injected: 1"}), ~s({"X Bad": "v"}), ~s({"X-Bad": 1})] do
        resp = error!(call!(base, "raise_headers", %{h: bad}), 500, "PGRST121")
        assert resp.headers["x-injected"] in [nil, []]
      end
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
