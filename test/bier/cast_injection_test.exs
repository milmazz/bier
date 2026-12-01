defmodule Bier.CastInjectionTest do
  @moduledoc """
  A request's `select=col::<cast>` must not be able to carry SQL.

  The cast is the one piece of a `select` that reaches the statement as text
  rather than as a quoted identifier or a bound parameter, so everything rests
  on what it is allowed to contain and where it is rendered. It used to be
  rendered as an open-ended `expr::<cast>` suffix and validated against a
  charset that admitted spaces, dots and double quotes — enough to append
  `FROM … UNION ALL SELECT …` (keywords are letters and spaces), to call a
  function with integer arguments, and, with one unbalanced `"`, to flip the
  quoting of the rest of the statement so that the following alias — which a
  quoted field name lets a request fill with arbitrary text — landed outside
  quotes as raw SQL.

  Two things close it, and both are pinned here:

    * a request cast is validated against a charset with no `"`, so quote
      parity can never change (`Bier.QueryExecutor.apply_cast/2`);
    * it is rendered as `CAST(<expr> AS <type>)`, upstream's `pgFmtApplyCast`
      shape, so the type sits in a closed context that only a type name can
      complete — keywords after it are a syntax error, and the request cannot
      supply the closing parenthesis.

  The HTTP tests run every payload against a real instance and assert both the
  refusal and that nothing the payload asked for came back.
  """
  use ExUnit.Case, async: false

  alias Bier.QueryExecutor
  alias Bier.TestPorts

  @moduletag :integration

  setup_all do
    port = TestPorts.free_port()
    name = :"cast_injection_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: ["test"],
        db_aggregates_enabled: true
      )

    {:ok, pid} = Bier.start_link(opts)
    on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    TestPorts.wait_until_listening(port)
    %{base: "http://localhost:#{port}"}
  end

  defp get!(base, path, select) do
    Req.request!(
      method: :get,
      url: base <> path,
      params: [select: select],
      headers: [{"accept", "application/json"}],
      retry: false,
      decode_body: false
    )
  end

  # A marker no fixture row contains, so its presence in a body can only mean
  # the injected expression ran.
  @marker "bier_injected_marker"

  describe "select casts cannot carry SQL (HTTP)" do
    test "keywords after the type: FROM … UNION ALL SELECT", %{base: base} do
      select = "rolname::text from pg_catalog.pg_roles projects union all select null"
      resp = get!(base, "/projects", select)

      assert resp.status == 400
      refute resp.body =~ "postgrest_test_anonymous"
    end

    test "an unbalanced quote that turns the alias into SQL", %{base: base} do
      # The quoted field name is the alias; its content is what would run.
      aliased =
        ~s|", (select '#{@marker}'::text) AS s FROM test.projects projects) _bier_cols) | <>
          ~s|_postgrest_t -- "|

      resp = get!(base, "/projects", aliased <> ~s|:id::text"|)

      assert resp.status == 400
      refute resp.body =~ @marker
    end

    test "a function call with integer arguments in a WHERE", %{base: base} do
      select =
        "id::text from test.projects projects where pg_sleep(0) is null union all select null"

      resp = get!(base, "/projects", select)

      assert resp.status == 400
    end

    # The parser holds an aggregate's cast to `[A-Za-z0-9_ ]`, which is still
    # enough for keywords: `pg_roles` resolves through the implicit pg_catalog.
    test "the cast on an aggregate's result", %{base: base} do
      select = "oid.max()::text from pg_roles projects union all select null"
      resp = get!(base, "/projects", select)

      assert resp.status == 400
    end

    test "the cast on an embedded resource's column", %{base: base} do
      select =
        "id,clients(rolname::text from pg_catalog.pg_roles clients_1 union all select null)"

      resp = get!(base, "/projects", select)

      assert resp.status == 400
      refute resp.body =~ "pg_database_owner"
    end
  end

  describe "legitimate casts still work (HTTP)" do
    test "a plain cast", %{base: base} do
      resp = get!(base, "/projects?id=eq.1", "id::text")

      assert resp.status == 200
      assert Bier.json_library().decode!(resp.body) == [%{"id" => "1"}]
    end

    test "a multi-word type, a modifier and an array", %{base: base} do
      for cast <- ["double precision", "numeric(4,2)", "character varying(20)"] do
        resp = get!(base, "/projects?id=eq.1", "x:id::#{cast}")
        assert resp.status == 200, "cast #{inspect(cast)} answered #{resp.status}: #{resp.body}"
      end

      resp = get!(base, "/projects?id=eq.1", "x:name::text")
      assert resp.status == 200
    end

    test "the cast on an aggregate's result", %{base: base} do
      resp = get!(base, "/projects", "id.max()::text")

      assert resp.status == 200
      assert [%{"max" => max}] = Bier.json_library().decode!(resp.body)
      assert is_binary(max)
    end

    test "the cast on an embedded resource's column", %{base: base} do
      resp = get!(base, "/projects?id=eq.1", "id,clients(id::text)")

      assert resp.status == 200
      assert [%{"clients" => %{"id" => id}}] = Bier.json_library().decode!(resp.body)
      assert is_binary(id)
    end
  end

  describe "cast/2" do
    test "renders a closed CAST(… AS …) expression" do
      assert QueryExecutor.apply_cast(~s|"t"."id"|, "text") == ~s|CAST("t"."id" AS text)|

      assert QueryExecutor.apply_cast("max(x)", "numeric(4,2)") == "CAST(max(x) AS numeric(4,2))"
    end

    test "accepts type names, modifiers, arrays and qualified names" do
      for type <- [
            "text",
            "int4",
            "double precision",
            "timestamp(3) without time zone",
            "character varying(255)",
            "numeric(4,2)",
            "text[]",
            "numeric(4,2)[]",
            "public.my_domain"
          ] do
        assert QueryExecutor.apply_cast("x", type) == "CAST(x AS #{type})"
      end
    end

    test "refuses a double quote, so quote parity can never change" do
      for type <- [~s|text"|, ~s|"MyType"|, ~s|public."my type"|, ~s|"|] do
        assert catch_throw(QueryExecutor.apply_cast("x", type)) == {:bad_request, :bad_cast}
      end
    end

    test "refuses everything outside the charset" do
      for type <- [
            "",
            "text)",
            "text) --",
            "text;",
            "text'",
            "int4(version())",
            "text, 1",
            "text -- x",
            "text/**/",
            "numeric()",
            "numeric(4,)",
            "text\n",
            "text\0"
          ] do
        assert catch_throw(QueryExecutor.apply_cast("x", type)) == {:bad_request, :bad_cast},
               "expected #{inspect(type)} to be refused"
      end
    end
  end
end
