defmodule Bier.QueryExecutorCountTest do
  # The full-set window count (`count(*) OVER()`) must be emitted only when the
  # `Prefer: count=` mode consumes it (:exact/:estimated). For :none (the
  # default) and :planned it forces Postgres to materialize the whole filtered
  # set through a WindowAgg before LIMIT applies, defeating top-N plans.
  use ExUnit.Case, async: false

  setup_all do
    opts = Bier.ConformanceServer.base_opts()
    conn_opts = Keyword.take(opts, [:hostname, :port, :database, :username, :password])
    {:ok, conn} = Postgrex.start_link(conn_opts)
    rels = Bier.Introspection.run(conn, ["test"])
    %{conn: conn, rels: rels, projects: rels[{"test", "projects"}]}
  end

  test "count=none omits the window count", %{projects: projects, rels: rels} do
    {:ok, plan} = Bier.QueryParser.parse_request("id=gt.0&limit=2")

    assert {:ok, sql, _params} = Bier.QueryExecutor.build(projects, plan, rels, :json, :none)
    refute sql =~ "OVER()"
    assert sql =~ "count(*) AS full_count"
  end

  test "count=planned omits the window count", %{projects: projects, rels: rels} do
    {:ok, plan} = Bier.QueryParser.parse_request("id=gt.0&limit=2")

    assert {:ok, sql, _params} = Bier.QueryExecutor.build(projects, plan, rels, :json, :planned)
    refute sql =~ "OVER()"
  end

  test "count=exact and count=estimated keep the window count", %{projects: projects, rels: rels} do
    {:ok, plan} = Bier.QueryParser.parse_request("id=gt.0&limit=2")

    for mode <- [:exact, :estimated] do
      assert {:ok, sql, _params} = Bier.QueryExecutor.build(projects, plan, rels, :json, mode)
      assert sql =~ "count(*) OVER() AS _bier_full_count"
      assert sql =~ "coalesce(max(_postgrest_t._bier_full_count), 0) AS full_count"
    end
  end

  test "build/4 default (count=none) omits the window count", %{projects: projects, rels: rels} do
    {:ok, plan} = Bier.QueryParser.parse_request("")

    assert {:ok, sql, _params} = Bier.QueryExecutor.build(projects, plan, rels)
    refute sql =~ "OVER()"
  end

  test "the advanced (embed) path honors the count mode", %{projects: projects, rels: rels} do
    {:ok, plan} = Bier.QueryParser.parse_request("select=id,clients(id)&limit=2")

    assert {:ok, none_sql, _} = Bier.QueryExecutor.build(projects, plan, rels, :json, :none)
    refute none_sql =~ "OVER()"

    assert {:ok, exact_sql, _} = Bier.QueryExecutor.build(projects, plan, rels, :json, :exact)
    assert exact_sql =~ "count(*) OVER() AS _bier_full_count"
  end

  test "no-window query executes and returns the same body", %{
    conn: conn,
    projects: projects,
    rels: rels
  } do
    {:ok, plan} = Bier.QueryParser.parse_request("id=gt.0&order=id.asc&limit=2")

    {:ok, none_sql, none_params} = Bier.QueryExecutor.build(projects, plan, rels, :json, :none)
    {:ok, exact_sql, exact_params} = Bier.QueryExecutor.build(projects, plan, rels, :json, :exact)

    %Postgrex.Result{rows: [[none_body, page_count | _response_gucs]]} =
      Postgrex.query!(conn, none_sql, none_params)

    %Postgrex.Result{rows: [[exact_body, full_count | _response_gucs]]} =
      Postgrex.query!(conn, exact_sql, exact_params)

    assert none_body == exact_body
    assert page_count == 2
    assert full_count >= page_count
  end

  test "RPC build honors the count mode", %{projects: projects, rels: rels} do
    {:ok, plan} = Bier.QueryParser.parse_request("limit=5")
    fn_def = %{schema: "test", name: "getallprojects"}

    assert {:ok, none_sql, _} =
             Bier.QueryExecutor.build_function(fn_def, projects, [], plan, rels, :json, :none)

    refute none_sql =~ "OVER()"

    assert {:ok, exact_sql, _} =
             Bier.QueryExecutor.build_function(fn_def, projects, [], plan, rels, :json, :exact)

    refute exact_sql =~ "OVER()"
    assert exact_sql =~ "WITH _bier_cols AS ("
    assert exact_sql =~ "(SELECT count(*) FROM _bier_cols) AS full_count"
  end

  test "mutation representation never carries a window count", %{projects: projects, rels: rels} do
    {:ok, plan} = Bier.QueryParser.parse_request("select=id,name")
    source = {"INSERT INTO \"test\".\"projects\" (\"name\") VALUES ($1) RETURNING *", ["x"]}

    assert {:ok, sql, _params} =
             Bier.QueryExecutor.build_representation(projects, plan, rels, source)

    refute sql =~ "OVER()"
    assert sql =~ "(SELECT count(*) FROM pgrst_source) AS count"
  end

  test "the read statement ends in the two response GUC columns", %{
    conn: conn,
    projects: projects,
    rels: rels
  } do
    for query <- ["id=gt.0&limit=2", "select=id,clients(id)&limit=2"] do
      {:ok, plan} = Bier.QueryParser.parse_request(query)
      {:ok, sql, params} = Bier.QueryExecutor.build(projects, plan, rels)

      assert sql =~ Bier.QueryExecutor.response_guc_columns()

      assert %Postgrex.Result{
               columns: ["body", "full_count", "response_headers", "response_status"],
               rows: [[_body, _count, nil, nil]]
             } = Postgrex.query!(conn, sql, params)
    end
  end

  test "a call's and a write's statements do not carry them", %{projects: projects, rels: rels} do
    {:ok, plan} = Bier.QueryParser.parse_request("select=id,name")
    fn_def = %{schema: "test", name: "getallprojects"}
    source = {"INSERT INTO \"test\".\"projects\" (\"name\") VALUES ($1) RETURNING *", ["x"]}

    {:ok, call_sql, _} =
      Bier.QueryExecutor.build_function(fn_def, projects, [], plan, rels, :json, :none)

    {:ok, write_sql, _} = Bier.QueryExecutor.build_representation(projects, plan, rels, source)

    refute call_sql =~ "response_headers"
    refute write_sql =~ "response_headers"
  end

  test "the query a count is taken over keeps what drops a row", %{
    projects: projects,
    rels: rels
  } do
    count_sql = fn query ->
      {:ok, plan} = Bier.QueryParser.parse_request(query)
      {:ok, plan} = Bier.Embed.resolve_target_names(plan)
      {:ok, sql, _params} = Bier.QueryExecutor.build_count_query(projects, plan, rels)
      sql
    end

    assert count_sql.("select=id,clients!inner(id)") =~ "EXISTS (SELECT 1 FROM"

    assert count_sql.("select=id,clients()&clients=is.null") =~
             ~r/\(SELECT count\(\*\) FROM .+\) = 0/

    assert count_sql.("select=id,clients()&clients=not.is.null") =~
             ~r/\(SELECT count\(\*\) FROM .+\) > 0/

    assert count_sql.("select=id,clients()&or=(clients.is.null,id.eq.1)") =~
             ~r/\(SELECT count\(\*\) FROM .+\) = 0 OR /

    refute count_sql.("select=id,clients(id)") =~ "EXISTS"
  end
end
