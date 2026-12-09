defmodule Bier.ReadResponseGucsTest do
  @moduledoc """
  A relation read applies `response.headers` and `response.status` (#190).

  Upstream's `mainRead` (`Query/Statements.hs`) selects both settings in the
  read's one statement, and `actionResponse` passes them through
  `overrideStatusHeaders` after the 200/206/416 status is chosen
  (`Response.hs`). So a `db-pre-request` hook can set headers on a read, as on
  a call; and with no auth configured, where there is no transaction and no
  hook, a function the read itself calls (a computed column) can.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "read_gucs_test"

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
          "CREATE TABLE #{@schema}.tags (id int PRIMARY KEY, item_id int REFERENCES #{@schema}.items(id))",
          "INSERT INTO #{@schema}.items VALUES (1, 'one'), (2, 'two')",
          "CREATE FUNCTION #{@schema}.one() RETURNS int LANGUAGE sql STABLE AS $$ SELECT 1 $$",
          """
          CREATE FUNCTION #{@schema}.stamp() RETURNS void LANGUAGE plpgsql AS $$
          DECLARE want text := current_setting('request.headers', true)::json->>'x-want';
          BEGIN
            IF want = 'status' THEN PERFORM set_config('response.status', '202', true);
            ELSIF want = 'bad-headers' THEN PERFORM set_config('response.headers', '{"X-Broken": 1}', true);
            ELSIF want = 'bad-status' THEN PERFORM set_config('response.status', 'nope', true);
            ELSIF want = 'vary' THEN PERFORM set_config('response.headers', '[{"Vary": "Accept, Prefer, X-Test-Vary"}]', true);
            ELSE PERFORM set_config('response.headers', '[{"Cache-Control": "no-store"}, {"X-Hook": "ran"}]', true);
            END IF;
          END $$
          """,
          # A computed column that sets a header: the only way on an instance
          # with no auth.
          """
          CREATE FUNCTION #{@schema}.seen(#{@schema}.items) RETURNS boolean LANGUAGE plpgsql AS $$
          BEGIN PERFORM set_config('response.headers', '[{"X-Row-Seen": "yes"}]', true); RETURN true; END $$
          """,
          # A relation media handler, shaped like test.tsv_agg
          # (spec/fixtures/02_base.sql).
          """
          CREATE FUNCTION #{@schema}.items_tsv_trans(state text, next #{@schema}.items)
          RETURNS public."text/tab-separated-values" LANGUAGE sql AS
          $$ SELECT (state || next.id::text || E'\\n')::public."text/tab-separated-values" $$
          """,
          """
          CREATE AGGREGATE #{@schema}.items_tsv(#{@schema}.items) (
            initcond = '', stype = public."text/tab-separated-values", sfunc = #{@schema}.items_tsv_trans)
          """,
          "GRANT USAGE ON SCHEMA #{@schema} TO postgrest_test_anonymous",
          "GRANT SELECT ON ALL TABLES IN SCHEMA #{@schema} TO postgrest_test_anonymous"
        ] do
      Postgrex.query!(db, sql, [])
    end

    {hooked, hooked_pid} =
      start_instance(
        Keyword.merge(Bier.ConformanceServer.auth_opts(),
          db_schemas: [@schema],
          db_pre_request: "#{@schema}.stamp"
        )
      )

    {plain, plain_pid} =
      start_instance(Keyword.merge(base, db_schemas: [@schema]))

    on_exit(fn ->
      for pid <- [hooked_pid, plain_pid], Process.alive?(pid), do: stop_instance(pid)
      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{hooked: hooked, plain: plain}
  end

  defp start_instance(opts) do
    port = TestPorts.free_port()

    opts =
      Keyword.merge(opts,
        name: :"read_gucs_#{System.unique_integer([:positive])}",
        router: [port: port, scheme: :http],
        pool_size: 2
      )

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)
    {"http://127.0.0.1:#{port}", pid}
  end

  defp get!(base, path, headers \\ []), do: request!(base, :get, path, headers)

  defp request!(base, method, path, headers) do
    Req.request!(
      method: method,
      url: base <> path,
      headers: headers,
      retry: false,
      decode_body: false
    )
  end

  test "a pre-request hook's headers are on a relation GET and HEAD, as on a call", %{
    hooked: base
  } do
    for method <- [:get, :head] do
      resp = request!(base, method, "/items", [])
      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.headers["cache-control"] == ["no-store"]
      assert resp.headers["x-hook"] == ["ran"]
    end

    assert get!(base, "/rpc/one").headers["x-hook"] == ["ran"]
  end

  test "on the embed (advanced) statement too", %{hooked: base} do
    resp = get!(base, "/items?select=id,tags(id)&order=id")
    assert resp.headers["x-hook"] == ["ran"]

    assert Bier.json_library().decode!(resp.body) == [
             %{"id" => 1, "tags" => []},
             %{"id" => 2, "tags" => []}
           ]
  end

  test "its status replaces the read's", %{hooked: base} do
    resp = get!(base, "/items?select=id&order=id", [{"x-want", "status"}])
    assert resp.status == 202
    assert Bier.json_library().decode!(resp.body) == [%{"id" => 1}, %{"id" => 2}]
  end

  test "a Vary it sets replaces the default", %{hooked: base} do
    assert get!(base, "/items", [{"x-want", "vary"}]).headers["vary"] == [
             "Accept, Prefer, X-Test-Vary"
           ]
  end

  test "a value that is not a header list or a status fails the read", %{hooked: base} do
    for {want, code} <- [{"bad-headers", "PGRST111"}, {"bad-status", "PGRST112"}] do
      resp = get!(base, "/items", [{"x-want", want}])
      assert resp.status == 500, "#{want}: got #{resp.status}: #{resp.body}"
      assert %{"code" => ^code} = Bier.json_library().decode!(resp.body)
    end
  end

  test "they are on a 416 too", %{hooked: base} do
    resp = get!(base, "/items?offset=10", [{"prefer", "count=exact"}])
    assert resp.status == 416
    assert resp.headers["content-range"] == ["*/2"]
    assert resp.headers["x-hook"] == ["ran"]
  end

  test "a read through a relation media handler carries them", %{hooked: base} do
    resp = get!(base, "/items?order=id", [{"accept", "text/tab-separated-values"}])
    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    assert resp.body == "1\n2\n"
    assert resp.headers["x-hook"] == ["ran"]
  end

  test "with no auth, what a function of the read sets is read in the same statement", %{
    plain: base
  } do
    resp = get!(base, "/items?select=id,seen&order=id")
    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    assert resp.headers["x-row-seen"] == ["yes"]
    assert get!(base, "/items?select=id").headers["x-row-seen"] in [nil, []]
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
