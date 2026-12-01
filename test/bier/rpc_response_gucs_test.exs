defmodule Bier.RpcResponseGucsTest do
  @moduledoc """
  A function's `response.headers` and `response.status` reach the response
  whatever renders its result (#183).

  Upstream folds them into every database-backed response the same way:
  `overrideStatusHeaders` takes the status when one is set, and
  `addHeadersIfNotIncluded` keeps the response's own headers only where the
  function did not set that header (`Response.hs`). So a function can choose
  its own `Content-Type` — the documented way to serve HTML or a file from a
  function returning the `*/*` domain.

  Bier read the two settings for every call and then dropped them when a custom
  media handler rendered the result, and on the other paths put its own
  `Content-Type` over the function's.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "rpc_gucs_test"

  setup_all do
    base = Bier.ConformanceServer.base_opts()

    conn_opts =
      base
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    db = start_supervised!({Postgrex, conn_opts})

    html = ~s([{"Content-Type": "text/html; charset=utf-8"}, {"X-Served-By": "a function"}])

    for sql <- [
          "DROP SCHEMA IF EXISTS #{@schema} CASCADE",
          "CREATE SCHEMA #{@schema}",
          "CREATE TABLE #{@schema}.items (id int PRIMARY KEY, name text)",
          "INSERT INTO #{@schema}.items VALUES (1, 'one'), (2, 'two')",
          # The `*/*` domain (over bytea) is part of the conformance fixtures.
          """
          CREATE FUNCTION #{@schema}.page() RETURNS public."*/*" LANGUAGE plpgsql AS $$
          BEGIN
            PERFORM set_config('response.headers', '#{html}', true);
            RETURN convert_to('<h1>hello</h1>', 'UTF8');
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.teapot() RETURNS public."*/*" LANGUAGE plpgsql AS $$
          BEGIN
            PERFORM set_config('response.status', '418', true);
            RETURN convert_to('short and stout', 'UTF8');
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.plain() RETURNS public."*/*" LANGUAGE sql AS
          $$ SELECT convert_to('bytes', 'UTF8')::public."*/*" $$
          """,
          """
          CREATE FUNCTION #{@schema}.bad_header() RETURNS public."*/*" LANGUAGE plpgsql AS $$
          BEGIN
            PERFORM set_config('response.headers', '[{"X-Broken": 1}]', true);
            RETURN convert_to('never sent', 'UTF8');
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.html_text() RETURNS text LANGUAGE plpgsql AS $$
          BEGIN
            PERFORM set_config('response.headers', '#{html}', true);
            RETURN '<h1>hello</h1>';
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.typed_rows() RETURNS SETOF int LANGUAGE plpgsql AS $$
          BEGIN
            PERFORM set_config('response.headers', '[{"Content-Type": "application/x-numbers"}]', true);
            RETURN QUERY SELECT generate_series(1, 2);
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.typed_items() RETURNS SETOF #{@schema}.items
          LANGUAGE plpgsql AS $$
          BEGIN
            PERFORM set_config('response.headers', '[{"Content-Type": "application/x-items"}]', true);
            PERFORM set_config('response.status', '202', true);
            RETURN QUERY SELECT * FROM #{@schema}.items ORDER BY id;
          END $$
          """
        ] do
      Postgrex.query!(db, sql, [])
    end

    port = TestPorts.free_port()

    opts =
      Keyword.merge(base,
        name: :"rpc_gucs_#{System.unique_integer([:positive])}",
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

  defp call!(base, function, headers \\ []) do
    Req.request!(
      method: :get,
      url: base <> "/rpc/" <> function,
      headers: headers,
      retry: false,
      decode_body: false
    )
  end

  describe "a function returning the */* domain" do
    test "sets its own Content-Type and headers", %{base: base} do
      resp = call!(base, "page")

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.body == "<h1>hello</h1>"
      assert resp.headers["content-type"] == ["text/html; charset=utf-8"]
      assert resp.headers["x-served-by"] == ["a function"]
    end

    test "sets its own status", %{base: base} do
      resp = call!(base, "teapot")

      assert resp.status == 418
      assert resp.body == "short and stout"
      assert resp.headers["content-type"] == ["application/octet-stream"]
    end

    test "is application/octet-stream when it sets nothing", %{base: base} do
      resp = call!(base, "plain")

      assert resp.status == 200
      assert resp.body == "bytes"
      assert resp.headers["content-type"] == ["application/octet-stream"]
    end

    test "is refused, not served, when what it set is not a header", %{base: base} do
      resp = call!(base, "bad_header")

      assert resp.status == 500, "got #{resp.status}: #{resp.body}"
      assert %{"code" => "PGRST111"} = Bier.json_library().decode!(resp.body)
    end
  end

  describe "any other function" do
    test "returning a scalar sets its own Content-Type", %{base: base} do
      resp = call!(base, "html_text")

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.headers["content-type"] == ["text/html; charset=utf-8"]
      assert resp.headers["x-served-by"] == ["a function"]
      # The body is still the function's result as Bier renders it.
      assert resp.body == ~s("<h1>hello</h1>")
    end

    test "returning a set of scalars does too", %{base: base} do
      resp = call!(base, "typed_rows")

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.headers["content-type"] == ["application/x-numbers"]
      assert Bier.json_library().decode!(resp.body) == [1, 2]
    end

    test "returning a set of rows does too, with its status", %{base: base} do
      resp = call!(base, "typed_items")

      assert resp.status == 202, "got #{resp.status}: #{resp.body}"
      assert resp.headers["content-type"] == ["application/x-items"]
      assert [%{"id" => 1}, %{"id" => 2}] = Bier.json_library().decode!(resp.body)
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
