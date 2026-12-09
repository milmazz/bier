defmodule Bier.CustomMediaFunctionsTest do
  @moduledoc """
  Functions returning a media-type domain (#196): which of them are media
  handlers, which requests a handler answers, and what it sends.

  Expected values are PostgREST v16.6's: `mediaHandlers` (`SchemaCache.hs`),
  `negotiateContent` (`Plan/Negotiate.hs`), `customFuncF`
  (`Query/SqlFragment.hs`).
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "media_fn_test"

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
          "CREATE TABLE #{@schema}.journal (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, note text)",
          ~s|CREATE DOMAIN #{@schema}."text/x-note" AS bytea|,
          """
          CREATE FUNCTION #{@schema}.none() RETURNS SETOF public."*/*" LANGUAGE plpgsql VOLATILE AS $$
          BEGIN
            INSERT INTO #{@schema}.journal (note) VALUES ('ran');
            RETURN;
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.two() RETURNS SETOF public."*/*" LANGUAGE sql STABLE AS
          $$ SELECT convert_to(x, 'UTF8')::public."*/*" FROM unnest(ARRAY['a', 'b']) x $$
          """,
          """
          CREATE FUNCTION #{@schema}.two_octets() RETURNS SETOF public."application/octet-stream"
          LANGUAGE sql STABLE AS
          $$ SELECT convert_to(x, 'UTF8')::public."application/octet-stream" FROM unnest(ARRAY['a', 'b']) x $$
          """,
          """
          CREATE FUNCTION #{@schema}.page() RETURNS public."*/*" LANGUAGE plpgsql STABLE AS $$
          BEGIN
            PERFORM set_config('response.headers', '[{"Content-Type": "text/html; charset=utf-8"}]', true);
            RETURN convert_to('<h1>hello</h1>', 'UTF8');
          END $$
          """,
          """
          CREATE FUNCTION #{@schema}.plain() RETURNS public."*/*" LANGUAGE sql STABLE AS
          $$ SELECT convert_to('bytes', 'UTF8')::public."*/*" $$
          """,
          """
          CREATE FUNCTION #{@schema}.note() RETURNS #{@schema}."text/x-note" LANGUAGE sql STABLE AS
          $$ SELECT convert_to('a note', 'UTF8')::#{@schema}."text/x-note" $$
          """,
          ~s|CREATE DOMAIN #{@schema}."text/x-memo" AS text|,
          ~s|CREATE DOMAIN #{@schema}."application/x-doc+json" AS json|,
          """
          CREATE FUNCTION #{@schema}.memo() RETURNS #{@schema}."text/x-memo" LANGUAGE sql STABLE AS
          $$ SELECT 'a memo'::#{@schema}."text/x-memo" $$
          """,
          """
          CREATE FUNCTION #{@schema}.doc() RETURNS #{@schema}."application/x-doc+json" LANGUAGE sql STABLE AS
          $$ SELECT '{"a": 1}'::#{@schema}."application/x-doc+json" $$
          """,
          ~s|CREATE DOMAIN #{@schema}."application/x-bin+json" AS jsonb|,
          """
          CREATE FUNCTION #{@schema}.bin() RETURNS #{@schema}."application/x-bin+json" LANGUAGE sql STABLE AS
          $$ SELECT '{"a": 1}'::#{@schema}."application/x-bin+json" $$
          """
        ] do
      Postgrex.query!(db, sql, [])
    end

    port = TestPorts.free_port()

    # `base_opts/0` rolls every request back; `none()` must leave its row.
    opts =
      Keyword.merge(base,
        name: :"media_fn_#{System.unique_integer([:positive])}",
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

    %{base: "http://127.0.0.1:#{port}", db: db}
  end

  setup %{db: db} do
    Postgrex.query!(db, "TRUNCATE #{@schema}.journal RESTART IDENTITY", [])
    :ok
  end

  describe "handler_mime/1" do
    test "reads the domain's name out of format_type's text" do
      mime = &Bier.CustomMedia.handler_mime(%{retset: &2, ret_type: &1})

      assert mime.(~s("*/*"), false) == "*/*"
      assert mime.(~s(public."application/vnd.geo2+json"), false) == "application/vnd.geo2+json"
      assert mime.("integer", false) == nil
      assert mime.(~s("*/*"), true) == nil

      # An array of the domain is another type: `mediaHandlers` joins on the
      # return type's own oid.
      assert mime.(~s("*/*"[]), false) == nil
      assert mime.(~s(public."application/octet-stream"[]), false) == nil
    end
  end

  describe "a set-returning function over a media domain is an ordinary call" do
    test "returning no rows is an empty array, and its write stands", %{base: base, db: db} do
      # Req would otherwise send `Accept: application/json`, which the
      # function's handler does not take today.
      resp = request!(:post, base <> "/rpc/none", json: %{}, headers: [{"accept", "*/*"}])

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.headers["content-type"] == ["application/json; charset=utf-8"]
      assert resp.body == "[]"
      assert notes(db) == ["ran"]
    end

    test "returning rows is a JSON array of them", %{base: base} do
      resp = request!(:get, base <> "/rpc/two")

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.headers["content-type"] == ["application/json; charset=utf-8"]
      assert Bier.json_library().decode!(resp.body) == ["\\x61", "\\x62"]
    end

    test "registers no octet-stream handler", %{base: base} do
      resp =
        request!(:get, base <> "/rpc/two_octets",
          headers: [{"accept", "application/octet-stream"}]
        )

      assert resp.status == 406, "got #{resp.status}: #{resp.body}"
      assert Bier.json_library().decode!(resp.body)["code"] == "PGRST107"
    end
  end

  describe "a function returning a media domain" do
    test "the */* domain answers any Accept", %{base: base} do
      resp = request!(:get, base <> "/rpc/page", headers: [{"accept", "text/html"}])

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.body == "<h1>hello</h1>"
      assert resp.headers["content-type"] == ["text/html; charset=utf-8"]

      # CustomMediaSpec: "app/bingo" is accepted and answered as octet-stream.
      # `(routine, */*)` is looked up before the built-in handler of a type, so
      # application/json and text/csv get the bytes too.
      for accept <- ["app/bingo", "application/json", "text/csv"] do
        resp = request!(:get, base <> "/rpc/plain", headers: [{"accept", accept}])

        assert {resp.status, resp.body, resp.headers["content-type"]} ==
                 {200, "bytes", ["application/octet-stream"]}
      end
    end

    test "the */* domain does not take the vendored types", %{base: base} do
      # `matchMT`: these keep their own handlers, "they cannot be overridden".
      object = [{"accept", "application/vnd.pgrst.object+json"}]
      resp = request!(:get, base <> "/rpc/plain", headers: object)

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"

      assert resp.headers["content-type"] ==
               ["application/vnd.pgrst.object+json; charset=utf-8"]

      assert Bier.json_library().decode!(resp.body) == "\\x6279746573"

      plan = [{"accept", "application/vnd.pgrst.plan+json"}]
      resp = request!(:get, base <> "/rpc/plain", headers: plan)

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert hd(resp.headers["content-type"]) =~ "application/vnd.pgrst.plan+json"
      assert [%{"Plan" => _}] = Bier.json_library().decode!(resp.body)
    end

    test "the function is not the handler when the request has a select other than *",
         %{base: base} do
      # `lookupHandler`: both routine-keyed probes are behind `when' defaultSelect`.
      resp = request!(:get, base <> "/rpc/page?select=x", headers: [{"accept", "text/html"}])

      assert resp.status == 406, "got #{resp.status}: #{resp.body}"
      assert Bier.json_library().decode!(resp.body)["code"] == "PGRST107"

      # `select=*` is the default select (`hasDefaultSelect`; an absent
      # `select` parses as "*"), so the function still answers.
      resp = request!(:get, base <> "/rpc/page?select=*", headers: [{"accept", "text/html"}])

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.body == "<h1>hello</h1>"
      assert resp.headers["content-type"] == ["text/html; charset=utf-8"]
    end

    test "a specific domain answers its own media type, as that type", %{base: base} do
      # The body is the value as PostgreSQL sends it: a bytea's bytes, a text's
      # text, a json's text as it was written.
      for {function, type, body} <- [
            {"note", "text/x-note", "a note"},
            {"memo", "text/x-memo", "a memo"},
            {"doc", "application/x-doc+json", ~s({"a": 1})}
          ] do
        resp = request!(:get, base <> "/rpc/" <> function, headers: [{"accept", type}])

        assert {resp.status, resp.body, resp.headers["content-type"]} == {200, body, [type]}
      end
    end

    test "a jsonb domain answers its text behind a 0x01 byte", %{base: base} do
      resp =
        request!(:get, base <> "/rpc/bin", headers: [{"accept", "application/x-bin+json"}])

      assert {resp.status, resp.body, resp.headers["content-type"]} ==
               {200, <<1>> <> ~s({"a": 1}), ["application/x-bin+json"]}
    end

    test "a specific domain does not answer */*, which is the built-in JSON", %{base: base} do
      # `lookupHandler`: nothing is keyed `(routine, */*)` for this function, so
      # `*/*` falls through to `(anyelement, */*)`.
      for headers <- [[], [{"accept", "*/*"}]] do
        resp = request!(:get, base <> "/rpc/note", headers: headers)

        assert resp.status == 200, "got #{resp.status}: #{resp.body}"
        assert resp.headers["content-type"] == ["application/json; charset=utf-8"]
        assert Bier.json_library().decode!(resp.body) == "\\x61206e6f7465"
      end

      # The first accepted type that anything serves is the pick.
      resp =
        request!(:get, base <> "/rpc/note", headers: [{"accept", "text/html, text/x-note"}])

      assert {resp.status, resp.body} == {200, "a note"}

      json_first = [{"accept", "application/json, text/x-note"}]
      resp = request!(:get, base <> "/rpc/note", headers: json_first)
      assert resp.headers["content-type"] == ["application/json; charset=utf-8"]
    end
  end

  defp request!(method, url, opts \\ []) do
    Req.request!([method: method, url: url, retry: false, decode_body: false] ++ opts)
  end

  defp notes(db) do
    Postgrex.query!(db, "SELECT note FROM #{@schema}.journal ORDER BY id", []).rows
    |> List.flatten()
  end

  # The instance is linked to the process that started it, which is gone by
  # the time `on_exit` runs.
  defp stop_instance(pid) do
    Supervisor.stop(pid)
  catch
    :exit, _reason -> :ok
  end
end
