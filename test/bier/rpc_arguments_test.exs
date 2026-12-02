defmodule Bier.RpcArgumentsTest do
  @moduledoc """
  How a call's arguments reach the routine (#176).

  PostgREST hands a JSON body to `json_to_record`, so a JSON value keeps its
  structure on the way to a parameter: an array becomes an array, an object a
  composite, and a `json`/`jsonb` parameter receives the value as JSON. Bier
  flattened every body value to text and cast the text, which only works for
  scalars. Also here: variadic parameters of a non-text type, overloads that a
  request does not tell apart (300 `PGRST203` upstream; Bier picked the first),
  `text/plain` and `text/xml` bodies for a single unnamed parameter, a routine
  name that needs percent-decoding, and a parameter name with a quote in it.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "rpc_args_test"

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
          "CREATE TYPE #{@schema}.pair AS (x int, y text)",
          """
          CREATE FUNCTION #{@schema}.sum_ids(ids int[]) RETURNS int LANGUAGE sql IMMUTABLE AS
          $$ SELECT coalesce(sum(i), 0)::int FROM unnest(ids) i $$
          """,
          """
          CREATE FUNCTION #{@schema}.dims(m int[]) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT array_dims(m) $$
          """,
          """
          CREATE FUNCTION #{@schema}.describe_jsonb(data jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE AS
          $$ SELECT jsonb_build_object('type', jsonb_typeof(data), 'value', data) $$
          """,
          """
          CREATE FUNCTION #{@schema}.describe_json(data json) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT json_typeof(data) $$
          """,
          """
          CREATE FUNCTION #{@schema}.pair_y(p #{@schema}.pair, sep text) RETURNS text
          LANGUAGE sql IMMUTABLE AS $$ SELECT (p).y || sep || (p).x $$
          """,
          """
          CREATE FUNCTION #{@schema}.plus_all(VARIADIC v int[]) RETURNS int LANGUAGE sql IMMUTABLE AS
          $$ SELECT sum(i)::int FROM unnest(v) i $$
          """,
          """
          CREATE FUNCTION #{@schema}.items_in(ids int[]) RETURNS SETOF #{@schema}.items LANGUAGE sql STABLE AS
          $$ SELECT * FROM #{@schema}.items WHERE id = ANY(ids) ORDER BY id $$
          """,
          """
          CREATE FUNCTION #{@schema}.items_named(VARIADIC names text[]) RETURNS SETOF #{@schema}.items
          LANGUAGE sql STABLE AS
          $$ SELECT * FROM #{@schema}.items WHERE name = ANY(names) ORDER BY id $$
          """,
          "CREATE FUNCTION #{@schema}.which(a int) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'one' $$",
          """
          CREATE FUNCTION #{@schema}.which(a int, b int DEFAULT 1) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT 'two' $$
          """,
          "CREATE FUNCTION #{@schema}.shout(text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT upper($1) $$",
          "CREATE FUNCTION #{@schema}.xml_text(xml) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT $1::text $$",
          ~s|CREATE FUNCTION #{@schema}."odd name"() RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'odd' $$|,
          ~s|CREATE FUNCTION #{@schema}.quoted_arg("we""ird" int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT $1 + 1 $$|
        ] do
      Postgrex.query!(db, sql, [])
    end

    port = TestPorts.free_port()
    name = :"rpc_args_#{System.unique_integer([:positive])}"

    opts =
      Keyword.merge(base,
        name: name,
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: [@schema]
      )

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)

    on_exit(fn ->
      if Process.alive?(pid), do: stop_instance(pid)
      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{base: "http://127.0.0.1:#{port}"}
  end

  defp call!(base, function, args, headers \\ []) do
    Req.request!(
      method: :post,
      url: base <> "/rpc/" <> function,
      json: args,
      headers: headers,
      retry: false,
      decode_body: false
    )
  end

  defp get!(base, path) do
    Req.request!(method: :get, url: base <> path, retry: false, decode_body: false)
  end

  defp post_raw!(base, function, body, content_type) do
    Req.request!(
      method: :post,
      url: base <> "/rpc/" <> function,
      body: body,
      headers: [{"content-type", content_type}],
      retry: false,
      decode_body: false
    )
  end

  defp ok!(resp) do
    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    Bier.json_library().decode!(resp.body)
  end

  describe "a JSON array argument" do
    test "becomes an array", %{base: base} do
      assert ok!(call!(base, "sum_ids", %{ids: [1, 2, 3]})) == 6
      assert ok!(call!(base, "sum_ids", %{ids: []})) == 0
    end

    test "of arrays becomes a multidimensional one", %{base: base} do
      assert ok!(call!(base, "dims", %{m: [[1, 2], [3, 4]]})) == "[1:2][1:2]"
    end

    test "and PostgreSQL's own array literal, as a string, still works", %{base: base} do
      assert ok!(call!(base, "sum_ids", %{ids: "{1,2,3}"})) == 6
    end

    test "reaches a routine returning SETOF relation too", %{base: base} do
      assert [%{"id" => 1}, %{"id" => 3}] = ok!(call!(base, "items_in", %{ids: [1, 3]}))
    end
  end

  describe "a json/jsonb parameter receives the JSON value" do
    test "a string stays a string", %{base: base} do
      assert ok!(call!(base, "describe_jsonb", %{data: "hello"})) ==
               %{"type" => "string", "value" => "hello"}

      assert ok!(call!(base, "describe_jsonb", %{data: "123"})) ==
               %{"type" => "string", "value" => "123"}

      assert ok!(call!(base, "describe_json", %{data: "hello"})) == "string"
    end

    test "numbers, booleans, objects and arrays keep their type", %{base: base} do
      for {value, type} <- [
            {123, "number"},
            {true, "boolean"},
            {%{"a" => 1}, "object"},
            {[1, "two"], "array"}
          ] do
        assert ok!(call!(base, "describe_jsonb", %{data: value})) ==
                 %{"type" => type, "value" => value}
      end
    end
  end

  test "a JSON object argument becomes a composite", %{base: base} do
    assert ok!(call!(base, "pair_y", %{p: %{x: 7, y: "seven"}, sep: ":"})) == "seven:7"
  end

  describe "a variadic parameter of a non-text type" do
    test "takes repeated query parameters", %{base: base} do
      assert ok!(get!(base, "/rpc/plus_all?v=1&v=2&v=3")) == 6
      assert ok!(get!(base, "/rpc/plus_all?v=5")) == 5
    end

    test "takes a JSON array", %{base: base} do
      assert ok!(call!(base, "plus_all", %{v: [1, 2, 3]})) == 6
    end

    test "works on a routine returning SETOF relation", %{base: base} do
      assert [%{"id" => 1}, %{"id" => 2}] =
               ok!(get!(base, "/rpc/items_named?names=one&names=two"))
    end
  end

  describe "overloads a request does not tell apart" do
    test "are a 300 PGRST203 naming the candidates", %{base: base} do
      resp = get!(base, "/rpc/which?a=1")

      assert resp.status == 300, "got #{resp.status}: #{resp.body}"

      assert %{"code" => "PGRST203", "message" => message, "hint" => hint, "details" => nil} =
               Bier.json_library().decode!(resp.body)

      assert message =~ "Could not choose the best candidate function between: "
      assert message =~ "#{@schema}.which(a => integer)"
      assert message =~ "#{@schema}.which(a => integer, b => integer)"

      assert hint ==
               "Try renaming the parameters or the function itself in the database " <>
                 "so function overloading can be resolved"
    end

    test "are still resolved when the arguments do tell them apart", %{base: base} do
      assert ok!(get!(base, "/rpc/which?a=1&b=2")) == "two"
    end
  end

  describe "a single unnamed parameter takes the whole body" do
    test "text/plain into text", %{base: base} do
      assert ok!(post_raw!(base, "shout", "hello there", "text/plain")) == "HELLO THERE"
    end

    test "text/xml into xml", %{base: base} do
      assert ok!(post_raw!(base, "xml_text", "<a>1</a>", "text/xml")) == "<a>1</a>"
    end

    test "but only into a parameter of the body's own type", %{base: base} do
      resp = post_raw!(base, "xml_text", "plain", "text/plain")

      assert resp.status == 404, "got #{resp.status}: #{resp.body}"
      assert %{"code" => "PGRST202"} = Bier.json_library().decode!(resp.body)
    end
  end

  test "a routine name is percent-decoded like a relation name", %{base: base} do
    assert ok!(get!(base, "/rpc/odd%20name")) == "odd"
  end

  test "a parameter name with a double quote in it is quoted, not spliced", %{base: base} do
    assert ok!(call!(base, "quoted_arg", %{~s(we"ird) => 4})) == 5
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
