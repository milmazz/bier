defmodule Bier.Wal.AuthorizeAdversaryTest do
  @moduledoc """
  Adversarial probes of the lock-free `Bier.Wal.Authorize` (#164).

  The fixture is a FOUR-level partition tree that crosses schemas twice, so
  an ancestor line is longer than the two levels `AuthorizeLockFreeTest`
  uses, plus relations whose names need quoting:

      t                    PARTITION BY LIST (a)
      ├── t_x              PARTITION BY LIST (b)
      │   ├── other.t_x_y  PARTITION BY LIST (c)   (intermediate, OTHER schema)
      │   │   ├── t_x_y_1
      │   │   └── other.t_x_y_2
      │   └── t_x_z
      └── t_w
      solo, unpublished    ordinary tables
      "Mixed Case", "mixed case", "with.dot", "has""quote", "select"
      "wal_authz_adv Odd.""Q\"""."odd tbl" / .solo   (a schema needing quotes)
  """

  use ExUnit.Case, async: false

  alias Bier.Wal.Authorize

  @schema "wal_authz_adv"
  @other "wal_authz_adv_other"
  # A space, a capital, a dot and a double quote, all in a schema name.
  @odd ~s(wal_authz_adv Odd."Q")
  @odd_q ~s("wal_authz_adv Odd.""Q""")
  @pub "wal_authz_adv_pub"
  @role "postgrest_test_anonymous"

  @prompt_ms 3_000

  @all_cols MapSet.new(["id", "a", "b", "c", "note"])

  setup do
    {:ok, db} = connect()
    drop_all(db)

    for sql <- [
          "CREATE SCHEMA #{@schema}",
          "CREATE SCHEMA #{@other}",
          "CREATE SCHEMA #{@odd_q}",
          "CREATE TABLE #{@schema}.t (id int NOT NULL, a text NOT NULL, b text NOT NULL, " <>
            "c text NOT NULL, note text) PARTITION BY LIST (a)",
          "CREATE TABLE #{@schema}.t_x PARTITION OF #{@schema}.t FOR VALUES IN ('x') " <>
            "PARTITION BY LIST (b)",
          "CREATE TABLE #{@other}.t_x_y PARTITION OF #{@schema}.t_x FOR VALUES IN ('y') " <>
            "PARTITION BY LIST (c)",
          "CREATE TABLE #{@schema}.t_x_y_1 PARTITION OF #{@other}.t_x_y FOR VALUES IN ('1')",
          "CREATE TABLE #{@other}.t_x_y_2 PARTITION OF #{@other}.t_x_y FOR VALUES IN ('2')",
          "CREATE TABLE #{@schema}.t_x_z PARTITION OF #{@schema}.t_x FOR VALUES IN ('z')",
          "CREATE TABLE #{@schema}.t_w PARTITION OF #{@schema}.t FOR VALUES IN ('w')",
          "CREATE TABLE #{@schema}.solo (id int PRIMARY KEY, note text)",
          "CREATE TABLE #{@schema}.unpublished (id int PRIMARY KEY)",
          ~s|CREATE TABLE #{@schema}."Mixed Case" (id int PRIMARY KEY, "Col Umn" text)|,
          ~s|CREATE TABLE #{@schema}."mixed case" (id int PRIMARY KEY)|,
          ~s|CREATE TABLE #{@schema}."with.dot" (id int PRIMARY KEY)|,
          ~s|CREATE TABLE #{@schema}."has""quote" (id int PRIMARY KEY)|,
          ~s|CREATE TABLE #{@schema}."select" (id int PRIMARY KEY)|,
          ~s|CREATE TABLE #{@odd_q}."odd tbl" (id int PRIMARY KEY)|,
          ~s|CREATE TABLE #{@odd_q}.solo (id int PRIMARY KEY)|
        ],
        do: Postgrex.query!(db, sql, [])

    on_exit(fn ->
      {:ok, cleanup} = connect()
      drop_all(cleanup)
    end)

    %{db: db}
  end

  defp connect(pool_size \\ 1),
    do:
      Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, pool_size))

  defp drop_all(db) do
    %{rows: pubs} =
      Postgrex.query!(
        db,
        "SELECT quote_ident(pubname) FROM pg_publication WHERE pubname LIKE 'wal_authz_adv%' " <>
          "OR pubname = 'Wal Authz.Adv \"Pub\"'",
        []
      )

    for [pub] <- pubs, do: Postgrex.query!(db, "DROP PUBLICATION #{pub}", [])
    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@other} CASCADE", [])
    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@odd_q} CASCADE", [])
  end

  defp publish(db, definition, pub \\ @pub) do
    Postgrex.query!(db, "DROP PUBLICATION IF EXISTS #{pub}", [])
    Postgrex.query!(db, "CREATE PUBLICATION #{pub} #{definition}", [])
  end

  defp hold(sqls) do
    {:ok, locker} = connect()
    Postgrex.query!(locker, "BEGIN", [])
    for sql <- List.wrap(sqls), do: Postgrex.query!(locker, sql, [])
    locker
  end

  defp rollback(locker), do: Postgrex.query!(locker, "ROLLBACK", [])
  defp commit(locker), do: Postgrex.query!(locker, "COMMIT", [])

  defp promptly(within \\ @prompt_ms, fun) do
    task = Task.async(fun)

    case Task.yield(task, within) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> flunk("authorization did not answer within #{within}ms — it is waiting on a lock")
    end
  end

  defp show_timeout(conn) do
    %{rows: [[value]]} = Postgrex.query!(conn, "SHOW statement_timeout", [])
    value
  end

  defp backend_pid(conn) do
    %{rows: [[pid]]} = Postgrex.query!(conn, "SELECT pg_backend_pid()", [])
    pid
  end

  defp backend_state(db, pid) do
    %{rows: rows} =
      Postgrex.query!(db, "SELECT state FROM pg_stat_activity WHERE pid = $1", [pid])

    rows
  end

  defp server_version_num(db) do
    %{rows: [[num]]} =
      Postgrex.query!(db, "SELECT current_setting('server_version_num')::int", [])

    num
  end

  @schemas [@schema, @other, @odd]

  # Every relation of any kind in the three schemas, asked about at once as
  # the superuser: publication membership is the only gate left.
  defp admitted(db, pub \\ @pub) do
    %{rows: rows} =
      Postgrex.query!(
        db,
        "SELECT n.nspname, c.relname FROM pg_class c " <>
          "JOIN pg_namespace n ON n.oid = c.relnamespace " <>
          "WHERE n.nspname = ANY($1) AND c.relkind = ANY('{r,p,v,m,f}')",
        [@schemas]
      )

    candidates = Enum.map(rows, &List.to_tuple/1)
    db |> Authorize.columns(nil, pub, candidates) |> Map.keys() |> Enum.sort()
  end

  # The view opens the tables it lists; a lock_timeout keeps a surprise from
  # hanging the suite.
  defp listed_by_the_view(db, pub \\ @pub) do
    {:ok, rows} =
      Postgrex.transaction(db, fn conn ->
        Postgrex.query!(conn, "SET LOCAL lock_timeout = '4s'", [])

        Postgrex.query!(
          conn,
          "SELECT schemaname, tablename FROM pg_publication_tables " <>
            "WHERE pubname = $1 AND schemaname = ANY($2)",
          [pub, @schemas]
        ).rows
      end)

    rows |> Enum.map(&List.to_tuple/1) |> Enum.sort()
  end

  describe "names that need quoting" do
    test "mixed case, a space, a dot, a double quote and a reserved word match literally",
         %{db: db} do
      publish(
        db,
        ~s|FOR TABLE #{@schema}."Mixed Case", #{@schema}."with.dot", | <>
          ~s|#{@schema}."has""quote", #{@schema}."select", #{@odd_q}."odd tbl"|
      )

      assert {:ok, cols} =
               Authorize.check(db, nil, @pub, [
                 {@schema, "Mixed Case"},
                 {@schema, "with.dot"},
                 {@schema, ~s(has"quote)},
                 {@schema, "select"},
                 {@odd, "odd tbl"}
               ])

      assert cols[{@schema, "Mixed Case"}] == MapSet.new(["id", "Col Umn"])
      assert cols[{@odd, "odd tbl"}] == MapSet.new(["id"])
      assert map_size(cols) == 5

      assert admitted(db) == listed_by_the_view(db)

      # No case folding, no re-parsing of an already-quoted or dotted name:
      # each of these names a relation that is NOT the published one.
      for key <- [
            {@schema, "mixed case"},
            {@schema, "MIXED CASE"},
            {@schema, ~s("Mixed Case")},
            {String.upcase(@schema), "Mixed Case"},
            {~s("#{@schema}"), "Mixed Case"},
            {@schema, "with"},
            {"#{@schema}.with", "dot"},
            {@schema, "SELECT"},
            {@odd_q, "odd tbl"},
            {"wal_authz_adv Odd", ~s("Q".odd tbl)},
            {String.downcase(@odd), "odd tbl"},
            # Same relname as a published table's sibling, other schema.
            {@odd, "solo"},
            {"", "odd tbl"},
            {@schema, ""}
          ] do
        assert {:error, {:events_unknown_table, elem(key, 0) <> "." <> elem(key, 1)}} ==
                 Authorize.check(db, nil, @pub, [key]),
               "expected a refusal for #{inspect(key)}"
      end
    end

    test "a quoted schema is published by TABLES IN SCHEMA, and only it", %{db: db} do
      publish(db, "FOR TABLES IN SCHEMA #{@odd_q}")

      assert admitted(db) == [{@odd, "odd tbl"}, {@odd, "solo"}]
      assert admitted(db) == listed_by_the_view(db)

      # `solo` exists in both schemas; only the quoted schema's is published.
      assert {:error, {:events_unknown_table, "#{@schema}.solo"}} ==
               Authorize.check(db, nil, @pub, [{@odd, "solo"}, {@schema, "solo"}])
    end

    test "a publication name that needs quoting is matched literally", %{db: db} do
      odd_pub = ~s(Wal Authz.Adv "Pub")
      Postgrex.query!(db, ~s|DROP PUBLICATION IF EXISTS "Wal Authz.Adv ""Pub"""|, [])

      Postgrex.query!(
        db,
        ~s|CREATE PUBLICATION "Wal Authz.Adv ""Pub""" FOR TABLE #{@schema}.solo|,
        []
      )

      assert {:ok, _cols} = Authorize.check(db, nil, odd_pub, [{@schema, "solo"}])

      for wrong <- [~s("Wal Authz.Adv ""Pub"""), String.downcase(odd_pub), "", "%"] do
        assert {:error, {:events_unknown_table, "#{@schema}.solo"}} ==
                 Authorize.check(db, nil, wrong, [{@schema, "solo"}])
      end
    end

    test "FOR ALL TABLES never admits PostgreSQL's own relations", %{db: db} do
      publish(db, "FOR ALL TABLES")

      # information_schema.sql_features is an ordinary, permanent `relkind =
      # 'r'` table: only the FirstNormalObjectId rule keeps it out.
      own = [
        {"pg_catalog", "pg_class"},
        {"pg_catalog", "pg_publication_rel"},
        {"information_schema", "sql_features"}
      ]

      %{rows: [[listed]]} =
        Postgrex.query!(
          db,
          "SELECT count(*) FROM pg_publication_tables WHERE pubname = $1 " <>
            "AND schemaname = ANY('{pg_catalog,information_schema,pg_toast}')",
          [@pub]
        )

      assert listed == 0
      assert Authorize.columns(db, nil, @pub, own) == %{}
      # ...while an ordinary user table IS admitted by the same call.
      assert Map.keys(Authorize.columns(db, nil, @pub, [{@schema, "solo"} | own])) ==
               [{@schema, "solo"}]
    end
  end

  describe "request shapes" do
    test "the same table requested twice is one answer", %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo")

      assert {:ok, cols} =
               Authorize.check(db, nil, @pub, [{@schema, "solo"}, {@schema, "solo"}])

      assert cols == %{{@schema, "solo"} => MapSet.new(["id", "note"])}

      assert {:error, {:events_unknown_table, "#{@schema}.unpublished"}} ==
               Authorize.check(db, nil, @pub, [
                 {@schema, "solo"},
                 {@schema, "unpublished"},
                 {@schema, "solo"},
                 {@schema, "unpublished"}
               ])
    end

    test "an empty request is an empty answer", %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo")
      assert {:ok, %{}} == Authorize.check(db, nil, @pub, [])
      assert %{} == Authorize.columns(db, nil, @pub, [])
    end

    test "hundreds of tables in one call: published, unpublished and nonexistent mixed",
         %{db: db} do
      for i <- 1..60,
          do: Postgrex.query!(db, "CREATE TABLE #{@schema}.many_#{i} (id int, v text)", [])

      published = for i <- 1..60, rem(i, 2) == 0, do: {@schema, "many_#{i}"}
      unpublished = for i <- 1..60, rem(i, 2) == 1, do: {@schema, "many_#{i}"}
      ghosts = for i <- 1..300, do: {@schema, "ghost_#{i}"}

      publish(
        db,
        "FOR TABLE " <> Enum.map_join(published, ", ", fn {s, t} -> "#{s}.#{t}" end)
      )

      # Deterministic interleave, with the tree's relations thrown in.
      request =
        (published ++ unpublished ++ ghosts ++ [{@schema, "t"}, {@schema, "t_w"}])
        |> Enum.sort_by(fn {_s, t} -> :erlang.phash2(t) end)

      started = System.monotonic_time(:millisecond)
      authorized = promptly(fn -> Authorize.columns(db, nil, @pub, request) end)
      elapsed = System.monotonic_time(:millisecond) - started

      assert authorized |> Map.keys() |> Enum.sort() == Enum.sort(published)
      assert Enum.all?(authorized, fn {_k, cols} -> cols == MapSet.new(["id", "v"]) end)
      assert elapsed < 2_000, "one call for #{length(request)} tables took #{elapsed}ms"

      # The verdict names the FIRST failing table in REQUEST order.
      {fs, ft} = Enum.find(request, &(&1 not in published))

      assert {:error, {:events_unknown_table, "#{fs}.#{ft}"}} ==
               Authorize.check(db, nil, @pub, request)

      assert {:ok, ^authorized} = Authorize.check(db, nil, @pub, Enum.shuffle(published))
    end

    test "a nonexistent publication refuses everything, uniformly", %{db: db} do
      publish(db, "FOR ALL TABLES")

      assert %{} ==
               Authorize.columns(db, nil, "wal_authz_adv_no_such_pub", [
                 {@schema, "solo"},
                 {@schema, "t"},
                 {@schema, "t_w"},
                 {@schema, "nope"}
               ])

      assert {:error, {:events_unknown_table, "#{@schema}.solo"}} ==
               Authorize.check(db, nil, "wal_authz_adv_no_such_pub", [{@schema, "solo"}])
    end

    test "a table published by two publications is judged per publication", %{db: db} do
      pub2 = @pub <> "_2"
      publish(db, "FOR TABLE #{@schema}.solo, #{@schema}.t_w")

      publish(
        db,
        "FOR TABLE #{@schema}.solo, #{@schema}.t WITH (publish_via_partition_root = true)",
        pub2
      )

      # Under the first, the leaf is named and the root is not; under the
      # second (via root) it is the other way round. Neither leaks into the
      # other's answer.
      assert admitted(db, @pub) == [{@schema, "solo"}, {@schema, "t_w"}]
      assert admitted(db, pub2) == [{@schema, "solo"}, {@schema, "t"}]
      assert admitted(db, @pub) == listed_by_the_view(db, @pub)
      assert admitted(db, pub2) == listed_by_the_view(db, pub2)
    end

    test "a publication that publishes only some operations still lists its tables", %{db: db} do
      for publish_opt <- ["insert", "update, delete", "truncate", ""] do
        publish(db, "FOR TABLE #{@schema}.solo, #{@schema}.t WITH (publish = '#{publish_opt}')")
        listed = listed_by_the_view(db)
        refute listed == []
        assert admitted(db) == listed, "publish = '#{publish_opt}'"
      end
    end
  end

  describe "roles" do
    test "a role that does not exist raises undefined_object, and leaves the connection clean",
         %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo")
      {:ok, pool} = connect()
      pid = backend_pid(pool)

      for fun <- [&Authorize.check/4, &Authorize.columns/4] do
        error =
          assert_raise Postgrex.Error, fn ->
            fun.(pool, "wal_authz_adv_no_such_role", @pub, [{@schema, "solo"}])
          end

        assert %Postgrex.Error{postgres: %{code: :undefined_object}} = error
      end

      # Same backend, not left inside the failed transaction, budget gone.
      assert backend_pid(pool) == pid
      assert backend_state(db, pid) == [["idle"]]
      assert show_timeout(pool) == "0"
      assert {:ok, _cols} = Authorize.check(pool, nil, @pub, [{@schema, "solo"}])
    end

    test "column grants on a partitioned root are the root's own", %{db: db} do
      Postgrex.query!(db, "GRANT USAGE ON SCHEMA #{@schema} TO #{@role}", [])
      Postgrex.query!(db, "GRANT SELECT (id, a) ON #{@schema}.t TO #{@role}", [])
      Postgrex.query!(db, "GRANT SELECT ON #{@schema}.t_w TO #{@role}", [])

      publish(db, "FOR TABLE #{@schema}.t WITH (publish_via_partition_root = true)")

      assert {:ok, cols} = Authorize.check(db, @role, @pub, [{@schema, "t"}])
      assert cols[{@schema, "t"}] == MapSet.new(["id", "a"])

      # The fully granted leaf is not what pgoutput names: refused.
      assert {:error, {:events_unknown_table, "#{@schema}.t_w"}} ==
               Authorize.check(db, @role, @pub, [{@schema, "t_w"}])

      publish(db, "FOR TABLE #{@schema}.t WITH (publish_via_partition_root = false)")

      assert {:ok, cols} = Authorize.check(db, @role, @pub, [{@schema, "t_w"}])
      assert cols[{@schema, "t_w"}] == @all_cols

      # A sibling leaf with no grant of its own does not inherit the root's.
      for refused <- ["t", "t_x_z"] do
        assert {:error, {:events_unknown_table, "#{@schema}.#{refused}"}} ==
                 Authorize.check(db, @role, @pub, [{@schema, refused}])
      end
    end

    test "RLS on a partition and on its root are separate gates", %{db: db} do
      Postgrex.query!(db, "ALTER TABLE #{@schema}.t_w ENABLE ROW LEVEL SECURITY", [])

      publish(db, "FOR TABLE #{@schema}.t WITH (publish_via_partition_root = true)")
      # RLS on a partition alone does not close the root (moduledoc).
      assert {:ok, _} = Authorize.check(db, nil, @pub, [{@schema, "t"}])

      publish(db, "FOR TABLE #{@schema}.t WITH (publish_via_partition_root = false)")

      assert {:error, {:events_unknown_table, "#{@schema}.t_w"}} ==
               Authorize.check(db, nil, @pub, [{@schema, "t_x_z"}, {@schema, "t_w"}])

      assert {:ok, _} = Authorize.check(db, nil, @pub, [{@schema, "t_x_z"}])

      Postgrex.query!(db, "ALTER TABLE #{@schema}.t ENABLE ROW LEVEL SECURITY", [])
      # RLS on the root does not close a leaf that is named as itself...
      assert {:ok, _} = Authorize.check(db, nil, @pub, [{@schema, "t_x_z"}])

      publish(db, "FOR TABLE #{@schema}.t WITH (publish_via_partition_root = true)")
      # ...but it closes the root when the root is what is named.
      assert {:error, {:events_unknown_table, "#{@schema}.t"}} ==
               Authorize.check(db, nil, @pub, [{@schema, "t"}])
    end
  end

  describe "locks and concurrent DDL" do
    test "a locked table that is requested but NOT published does not hold authorization",
         %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo")

      locker =
        hold([
          "LOCK TABLE #{@schema}.unpublished IN ACCESS EXCLUSIVE MODE",
          "LOCK TABLE #{@schema}.t IN ACCESS EXCLUSIVE MODE"
        ])

      assert {:error, {:events_unknown_table, "#{@schema}.unpublished"}} ==
               promptly(fn ->
                 Authorize.check(db, nil, @pub, [{@schema, "solo"}, {@schema, "unpublished"}])
               end)

      assert {:error, {:events_unknown_table, "#{@schema}.t"}} ==
               promptly(fn -> Authorize.check(db, nil, @pub, [{@schema, "t"}]) end)

      assert {:ok, _} = promptly(fn -> Authorize.check(db, nil, @pub, [{@schema, "solo"}]) end)

      rollback(locker)
    end

    test "an uncommitted DROP of a published table does not hold authorization", %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo, #{@schema}.unpublished")
      locker = hold("DROP TABLE #{@schema}.solo")

      # Not committed: the catalogs still say it is there and published.
      assert {:ok, cols} =
               promptly(fn -> Authorize.check(db, nil, @pub, [{@schema, "solo"}]) end)

      assert cols[{@schema, "solo"}] == MapSet.new(["id", "note"])

      commit(locker)

      assert {:error, {:events_unknown_table, "#{@schema}.solo"}} ==
               Authorize.check(db, nil, @pub, [{@schema, "solo"}])

      assert admitted(db) == listed_by_the_view(db)
    end

    test "an uncommitted plain DETACH PARTITION does not hold authorization", %{db: db} do
      publish(db, "FOR TABLE #{@schema}.t, #{@schema}.solo")
      locker = hold("ALTER TABLE #{@schema}.t DETACH PARTITION #{@schema}.t_w")

      for table <- ["solo", "t_w", "t_x_z"] do
        assert {:ok, _} =
                 promptly(fn -> Authorize.check(db, nil, @pub, [{@schema, table}]) end),
               "#{table} while the DETACH is uncommitted"
      end

      commit(locker)

      # Detached: no longer under the published root, and not named itself.
      assert {:error, {:events_unknown_table, "#{@schema}.t_w"}} ==
               Authorize.check(db, nil, @pub, [{@schema, "t_w"}])

      assert admitted(db) == listed_by_the_view(db)
    end

    for {label, part} <- [
          {"a leaf", "#{@schema}.t_w"},
          {"an intermediate level", "#{@schema}.t_x"}
        ] do
      test "DETACH PARTITION CONCURRENTLY of #{label}, while it is still pending, " <>
             "agrees with the view",
           %{db: db} do
        part = unquote(part)

        # The pending detach holds a session-level SHARE UPDATE EXCLUSIVE on
        # the tree, which CREATE PUBLICATION ... FOR TABLE would wait on: all
        # the publications exist before it starts.
        pubs =
          for {suffix, definition} <- [
                {"d1", "FOR TABLE #{@schema}.t WITH (publish_via_partition_root = false)"},
                {"d2", "FOR TABLE #{@schema}.t WITH (publish_via_partition_root = true)"},
                {"d3",
                 "FOR TABLES IN SCHEMA #{@schema} WITH (publish_via_partition_root = true)"},
                {"d4",
                 "FOR TABLES IN SCHEMA #{@schema} WITH (publish_via_partition_root = false)"},
                {"d5", "FOR ALL TABLES WITH (publish_via_partition_root = true)"},
                {"d6", "FOR ALL TABLES WITH (publish_via_partition_root = false)"},
                {"d7",
                 "FOR TABLE #{@schema}.t, #{part}, #{@schema}.t_x_z " <>
                   "WITH (publish_via_partition_root = true)"},
                {"d8",
                 "FOR TABLES IN SCHEMA #{@other}, TABLE #{@schema}.t_x_z " <>
                   "WITH (publish_via_partition_root = true)"}
              ] do
            pub = "#{@pub}_#{suffix}"
            publish(db, definition, pub)
            pub
          end

        before = for pub <- pubs, into: %{}, do: {pub, listed_by_the_view(db, pub)}
        for pub <- pubs, do: assert(admitted(db, pub) == before[pub], "#{pub} before the detach")

        # A reader of the tree: DETACH ... CONCURRENTLY commits its first
        # transaction (marking the partition detach-pending) and then waits
        # for this one.
        reader = hold("SELECT count(*) FROM #{@schema}.t")
        {:ok, detacher} = connect()

        detach =
          Task.async(fn ->
            Postgrex.query(
              detacher,
              "ALTER TABLE #{@schema}.t DETACH PARTITION #{part} CONCURRENTLY",
              [],
              timeout: 30_000
            )
          end)

        Bier.SSETestClient.wait_until(
          fn ->
            %{rows: rows} =
              Postgrex.query!(
                db,
                "SELECT 1 FROM pg_inherits WHERE inhrelid = to_regclass($1) AND inhdetachpending",
                [part]
              )

            rows != []
          end,
          500
        )

        pending = for pub <- pubs, into: %{}, do: {pub, listed_by_the_view(db, pub)}

        for pub <- pubs do
          assert promptly(fn -> admitted(db, pub) end) == pending[pub],
                 "#{pub} while the detach is pending"
        end

        # The pending state is a real third state, or this proved nothing.
        refute pending == before

        rollback(reader)
        assert {:ok, _} = Task.await(detach, 30_000)

        for pub <- pubs do
          assert admitted(db, pub) == listed_by_the_view(db, pub), "#{pub} after the detach"
        end
      end
    end

    test "20 parallel checks through a 3-connection pool while a published root is locked",
         %{db: db} do
      publish(
        db,
        "FOR TABLE #{@schema}.t, #{@schema}.solo WITH (publish_via_partition_root = true)"
      )

      {:ok, pool} = connect(3)
      locker = hold("LOCK TABLE #{@schema}.t IN ACCESS EXCLUSIVE MODE")

      started = System.monotonic_time(:millisecond)

      results =
        1..20
        |> Enum.map(fn i ->
          Task.async(fn ->
            tables =
              if rem(i, 2) == 0, do: [{@schema, "t"}], else: [{@schema, "solo"}, {@schema, "t"}]

            Authorize.check(pool, nil, @pub, tables)
          end)
        end)
        |> Task.yield_many(@prompt_ms)

      elapsed = System.monotonic_time(:millisecond) - started
      rollback(locker)

      for {task, result} <- results do
        if result == nil, do: Task.shutdown(task, :brutal_kill)
        assert {:ok, {:ok, cols}} = result
        assert cols[{@schema, "t"}] == @all_cols
      end

      assert elapsed < @prompt_ms

      # Every pool connection is back to no budget and no open transaction.
      held = pool_snapshot(pool)
      assert held |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() == 3
      assert Enum.map(held, &elem(&1, 1)) == ["0", "0", "0"]

      %{rows: [[stuck]]} =
        Postgrex.query!(
          db,
          "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() " <>
            "AND state LIKE 'idle in transaction%' AND query LIKE '%pg_partition_ancestors%'",
          []
        )

      assert stuck == 0
    end
  end

  describe "a check that outruns its budget" do
    test "20 parallel checks behind a locked catalog all fail in bounded time, and the pool " <>
           "recovers",
         %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo")
      {:ok, pool} = connect(3)
      # Warm all three connections, so none is still connecting below.
      before = pool_snapshot(pool)
      assert Enum.map(before, &elem(&1, 1)) == ["0", "0", "0"]

      locker = hold("LOCK TABLE pg_catalog.pg_publication_rel IN ACCESS EXCLUSIVE MODE")
      started = System.monotonic_time(:millisecond)

      results =
        1..20
        |> Enum.map(fn _ ->
          Task.async(fn ->
            try do
              Authorize.check(pool, nil, @pub, [{@schema, "solo"}])
            rescue
              # The two classes both callers rescue.
              error in [Postgrex.Error, DBConnection.ConnectionError] -> {:raised, error}
            end
          end)
        end)
        |> Task.yield_many(13_000)

      elapsed = System.monotonic_time(:millisecond) - started
      rollback(locker)

      outcomes =
        for {task, result} <- results do
          if result == nil, do: Task.shutdown(task, :brutal_kill)

          case result do
            {:ok, {:raised, %Postgrex.Error{postgres: %{code: code}}}} -> code
            {:ok, {:raised, %DBConnection.ConnectionError{}}} -> :pool_refused
            other -> {:unexpected, other}
          end
        end

      # Nobody got an answer, nobody hung, and nothing but the server's own
      # cancel or the pool's own queue refusal ended a request.
      assert Enum.uniq(outcomes) -- [:query_canceled, :pool_refused] == [],
             inspect(Enum.frequencies(outcomes))

      assert :query_canceled in outcomes
      assert elapsed < 12_000, "took #{elapsed}ms: #{inspect(Enum.frequencies(outcomes))}"

      # All three connections are usable, outside any transaction, no budget.
      afterwards = pool_snapshot(pool)
      assert Enum.map(afterwards, &elem(&1, 1)) == ["0", "0", "0"]
      assert {:ok, _} = Authorize.check(pool, nil, @pub, [{@schema, "solo"}])

      # "The server's own cancel (57014) should be what ends a slow query,
      # not a dropped connection" (`Authorize.columns/4`): the pool still
      # holds the three backends it started with.
      #
      # The client deadline also counts the time spent QUEUED for a
      # connection, so it has to cover a wait behind a first wave of stuck
      # checks plus a budget of the request's own. At twice the budget it did
      # not: the second wave had ~5s of deadline left for a 5s budget, the
      # deadline won, and all three connections were dropped.
      assert Enum.sort(Enum.map(afterwards, &elem(&1, 0))) ==
               Enum.sort(Enum.map(before, &elem(&1, 0))),
             "connections were dropped and replaced; took #{elapsed}ms: " <>
               inspect(Enum.frequencies(outcomes))
    end

    @tag :integration
    test "GET /events?table= answers 500 57014 within the budget, then serves again",
         %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo")
      port = Bier.TestPorts.free_port()

      opts =
        Keyword.merge(Bier.ConformanceServer.base_opts(),
          name: :"wal_authz_adv_#{System.unique_integer([:positive])}",
          pool_size: 2,
          db_schemas: [@schema],
          db_channel_enabled: false,
          events_publication: @pub,
          events_heartbeat_interval: 50,
          router: [port: port, scheme: :http]
        )

      start_supervised!({Bier, opts})
      Bier.TestPorts.wait_until_listening(port)
      wait_wal_streaming(db, opts[:name])

      locker = hold("LOCK TABLE pg_catalog.pg_publication_rel IN ACCESS EXCLUSIVE MODE")
      started = System.monotonic_time(:millisecond)

      resp =
        Req.get!("http://127.0.0.1:#{port}/events?table=solo",
          headers: [accept: "text/event-stream"],
          retry: false,
          receive_timeout: 13_000
        )

      elapsed = System.monotonic_time(:millisecond) - started
      rollback(locker)

      assert resp.status == 500
      assert inspect(resp.body) =~ "57014"
      assert elapsed < 8_000, "the 500 took #{elapsed}ms"

      # The instance's pool is not left short a connection or inside a
      # transaction: the same subscription is served right away.
      for _ <- 1..3 do
        sock = Bier.SSETestClient.connect_sse(port, "/events?table=solo")
        assert Bier.SSETestClient.recv_until(sock, ": connected") =~ "200 OK"
        :gen_tcp.close(sock)
      end
    end
  end

  # One `{backend_pid, statement_timeout}` per connection of a 3-connection
  # pool: three overlapping checkouts, so all three are looked at.
  defp pool_snapshot(pool) do
    1..3
    |> Enum.map(fn _ ->
      Task.async(fn ->
        {:ok, seen} =
          Postgrex.transaction(pool, fn conn ->
            Process.sleep(300)
            {backend_pid(conn), show_timeout(conn)}
          end)

        seen
      end)
    end)
    |> Task.await_many(5_000)
  end

  # Scoped to this instance's own slot, as in `Bier.Wal.PartitionTest`.
  defp wait_wal_streaming(db, name) do
    prefix = "bier_#{:erlang.phash2(name)}_%"

    Bier.SSETestClient.wait_until(
      fn ->
        %{rows: rows} =
          Postgrex.query!(
            db,
            """
            SELECT 1 FROM pg_stat_replication sr
            JOIN pg_replication_slots rs ON rs.active_pid = sr.pid
            WHERE rs.slot_name LIKE $1 AND sr.state = 'streaming'
            """,
            [prefix]
          )

        rows != []
      end,
      500
    )
  end

  describe "the statement_timeout budget stays inside the check" do
    test "a successful check leaves the pooled connection's statement_timeout as it found it",
         %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo")
      {:ok, pool} = connect()

      assert show_timeout(pool) == "0"
      assert {:ok, _} = Authorize.check(pool, nil, @pub, [{@schema, "solo"}])
      assert show_timeout(pool) == "0"

      # A looser session setting comes back as itself, not as the budget...
      Postgrex.query!(pool, "SET statement_timeout = '7s'", [])
      assert {:ok, _} = Authorize.check(pool, nil, @pub, [{@schema, "solo"}])
      assert show_timeout(pool) == "7s"

      # ...and so does a stricter one, and a refusal changes nothing either.
      Postgrex.query!(pool, "SET statement_timeout = '250ms'", [])
      assert {:error, _} = Authorize.check(pool, nil, @pub, [{@schema, "nope"}])
      assert show_timeout(pool) == "250ms"
    end

    test "after a 57014 cancel the same connection is back, clean, with no budget", %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo")
      {:ok, pool} = connect()
      pid = backend_pid(pool)
      assert show_timeout(pool) == "0"

      locker = hold("LOCK TABLE pg_catalog.pg_publication_rel IN ACCESS EXCLUSIVE MODE")

      error =
        promptly(9_000, fn ->
          assert_raise Postgrex.Error, fn ->
            Authorize.check(pool, nil, @pub, [{@schema, "solo"}])
          end
        end)

      rollback(locker)

      assert %Postgrex.Error{postgres: %{code: :query_canceled}} = error
      # Cancelled server-side: the backend survived, it was not disconnected.
      assert backend_pid(pool) == pid
      assert backend_state(db, pid) == [["idle"]]
      assert show_timeout(pool) == "0"
      assert {:ok, _} = Authorize.check(pool, nil, @pub, [{@schema, "solo"}])
    end

    test "a failure inside the caller's transaction still surfaces as undefined_object",
         %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo")
      {:ok, pool} = connect()
      test_pid = self()

      outer =
        Postgrex.transaction(pool, fn conn ->
          error =
            assert_raise Postgrex.Error, fn ->
              Authorize.columns(conn, "wal_authz_adv_no_such_role", @pub, [{@schema, "solo"}])
            end

          send(test_pid, {:code, error.postgres.code})
          :reached_the_end
        end)

      assert_received {:code, :undefined_object}
      # The statement failed inside the caller's transaction, so PostgreSQL
      # has aborted it: the caller is told, rather than handed a commit.
      assert outer == {:error, :rollback}
      assert show_timeout(pool) == "0"
      assert {:ok, _} = Authorize.check(pool, nil, @pub, [{@schema, "solo"}])
    end

    test "setting the budget cannot itself wait on a catalog lock", %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo")

      # The budget is set BEFORE any budget is in force, so whatever sets it
      # must not be able to wait. A query over `pg_settings` could: on a
      # backend that has never expanded that view it reads the view's rule
      # from pg_rewrite, and a `VACUUM FULL pg_rewrite` — the lock below —
      # would hold it until the client deadline dropped the connection. SHOW
      # and SET LOCAL read no catalog, and the authorization query no view,
      # so on a cold backend nothing waits at all.
      {:ok, cold} = connect()
      locker = hold("LOCK TABLE pg_catalog.pg_rewrite IN ACCESS EXCLUSIVE MODE")

      assert {:ok, _cols} =
               promptly(fn -> Authorize.check(cold, nil, @pub, [{@schema, "solo"}]) end)

      rollback(locker)
    end

    test "on a cold backend behind a catalog the query does read, the budget is what ends it",
         %{db: db} do
      publish(db, "FOR TABLE #{@schema}.solo")

      # pg_attribute is a catalog the authorization query reads. The budget
      # statements still go through (a stricter operator setting keeps this
      # quick: SET is a utility statement, so the backend stays cold), and
      # the query is then cancelled by the server — on a connection that
      # survives, not by a client deadline that drops it.
      {:ok, cold} = connect()
      Postgrex.query!(cold, "SET statement_timeout = '700ms'", [])
      locker = hold("LOCK TABLE pg_catalog.pg_attribute IN ACCESS EXCLUSIVE MODE")
      started = System.monotonic_time(:millisecond)

      result =
        promptly(fn ->
          try do
            Authorize.check(cold, nil, @pub, [{@schema, "solo"}])
          rescue
            error -> {:raised, error}
          end
        end)

      elapsed = System.monotonic_time(:millisecond) - started
      rollback(locker)

      assert {:raised, %Postgrex.Error{postgres: %{code: :query_canceled}}} = result,
             "after #{elapsed}ms: #{inspect(result)}"

      assert elapsed < 2_500
      assert show_timeout(cold) == "700ms"
      assert {:ok, _cols} = Authorize.check(cold, nil, @pub, [{@schema, "solo"}])
    end
  end

  describe "the catalog rule lists exactly what pg_publication_tables lists (deeper shapes)" do
    shapes = [
      {"the root of a four-level tree", "FOR TABLE #{@schema}.t", ""},
      {"the first intermediate alone", "FOR TABLE #{@schema}.t_x", ""},
      {"the deepest intermediate alone, in the other schema", "FOR TABLE #{@other}.t_x_y", ""},
      {"root plus the deepest intermediate, skipping a level",
       "FOR TABLE #{@schema}.t, #{@other}.t_x_y", ""},
      {"the first intermediate plus a leaf two levels below it",
       "FOR TABLE #{@schema}.t_x, #{@schema}.t_x_y_1", ""},
      {"a deepest leaf alone", "FOR TABLE #{@schema}.t_x_y_1", ""},
      {"every level of one line",
       "FOR TABLE #{@schema}.t, #{@schema}.t_x, #{@other}.t_x_y, #{@schema}.t_x_y_1", ""},
      {"two leaves of different parents", "FOR TABLE #{@other}.t_x_y_2, #{@schema}.t_w", ""},
      {"the schema holding only the deepest intermediate and one leaf",
       "FOR TABLES IN SCHEMA #{@other}", ""},
      {"the schema holding the root, with a level of the line elsewhere",
       "FOR TABLES IN SCHEMA #{@schema}", ""},
      {"a schema plus a directly listed leaf under that schema's intermediate",
       "FOR TABLES IN SCHEMA #{@other}, TABLE #{@schema}.t_x_y_1", ""},
      {"a schema plus a directly listed leaf outside its line",
       "FOR TABLES IN SCHEMA #{@other}, TABLE #{@schema}.t_w", ""},
      {"a schema plus the directly listed root from the other",
       "FOR TABLES IN SCHEMA #{@other}, TABLE #{@schema}.t", ""},
      {"a schema plus a directly listed leaf of its own",
       "FOR TABLES IN SCHEMA #{@schema}, TABLE #{@schema}.t_w", ""},
      {"a schema plus the first intermediate from the other, and a leaf",
       "FOR TABLES IN SCHEMA #{@other}, TABLE #{@schema}.t_x, #{@schema}.t_x_z", ""},
      {"a schema whose name needs quoting, plus a leaf",
       "FOR TABLES IN SCHEMA #{@odd_q}, TABLE #{@other}.t_x_y_2", ""},
      {"all three schemas", "FOR TABLES IN SCHEMA #{@schema}, #{@other}, #{@odd_q}", ""},
      {"all tables", "FOR ALL TABLES", ""},
      {"an insert-only publication of the root", "FOR TABLE #{@schema}.t",
       ", publish = 'insert'"},
      {"an insert-only schema publication", "FOR TABLES IN SCHEMA #{@other}",
       ", publish = 'insert'"},
      {"leaves with a column list and a row filter",
       "FOR TABLE #{@schema}.t_x_y_1 (id, a, b, c), #{@other}.t_x_y_2 WHERE (id > 0)", ""},
      # PostgreSQL only takes these two on a partitioned table via the root.
      {"a root with a column list", "FOR TABLE #{@schema}.t (id, a, b, c)", "", [true]},
      {"a deep intermediate with a row filter", "FOR TABLE #{@other}.t_x_y WHERE (id > 0)", "",
       [true]}
    ]

    shapes =
      Enum.map(shapes, fn
        {label, definition, extra} -> {label, definition, extra, [true, false]}
        four -> four
      end)

    for {label, definition, extra, settings} <- shapes, via_root <- settings do
      test "#{label} (publish_via_partition_root = #{via_root})", %{db: db} do
        publish(
          db,
          unquote(definition) <>
            " WITH (publish_via_partition_root = #{unquote(via_root)}#{unquote(extra)})"
        )

        listed = listed_by_the_view(db)
        refute listed == []
        assert admitted(db) == listed
      end
    end

    test "the deep shapes are not vacuous: the two settings disagree where they should",
         %{db: db} do
      publish(
        db,
        "FOR TABLE #{@schema}.t_x, #{@schema}.t_x_y_1 WITH (publish_via_partition_root = true)"
      )

      assert admitted(db) == [{@schema, "t_x"}]

      publish(
        db,
        "FOR TABLE #{@schema}.t_x, #{@schema}.t_x_y_1 WITH (publish_via_partition_root = false)"
      )

      assert admitted(db) == [
               {@schema, "t_x_y_1"},
               {@schema, "t_x_z"},
               {@other, "t_x_y_2"}
             ]
    end

    test "random publications over three shapes of the tree agree with the view", %{db: db} do
      # Deterministic: the same 2 x 3 x 90 publications on every run.
      :rand.seed(:exsss, {164, 168, 17})

      Postgrex.query!(db, "CREATE TABLE #{@schema}.inh_parent (id int PRIMARY KEY)", [])

      Postgrex.query!(
        db,
        "CREATE TABLE #{@other}.inh_child () INHERITS (#{@schema}.inh_parent)",
        []
      )

      tables = [
        "#{@schema}.t",
        "#{@schema}.t_x",
        "#{@other}.t_x_y",
        "#{@schema}.t_x_y_1",
        "#{@other}.t_x_y_2",
        "#{@schema}.t_x_z",
        "#{@schema}.t_w",
        "#{@schema}.solo",
        ~s|#{@schema}."Mixed Case"|,
        ~s|#{@odd_q}."odd tbl"|,
        "#{@schema}.inh_parent",
        "ONLY #{@schema}.inh_parent",
        "#{@other}.inh_child"
      ]

      schemas = [@schema, @other, @odd_q]

      random_definition = fn ->
        if :rand.uniform(12) == 1 do
          "FOR ALL TABLES"
        else
          picked =
            tables
            |> Enum.take_random(:rand.uniform(5) - 1)
            # `inh_parent` and `ONLY inh_parent` together is a duplicate.
            |> Enum.uniq_by(&String.replace(&1, "ONLY ", ""))

          in_schemas = Enum.take_random(schemas, :rand.uniform(3) - 1)

          parts =
            Enum.map(picked, &"TABLE #{&1}") ++ Enum.map(in_schemas, &"TABLES IN SCHEMA #{&1}")

          case parts do
            [] -> "FOR TABLE #{Enum.random(tables)}"
            parts -> "FOR " <> Enum.join(parts, ", ")
          end
        end
      end

      reshapes = [
        # The tree as the fixture built it.
        [],
        # t_x leaves with its whole subtree: two separate trees.
        ["ALTER TABLE #{@schema}.t DETACH PARTITION #{@schema}.t_x"],
        # ...and its deep intermediate moves under the root directly.
        [
          "ALTER TABLE #{@schema}.t_x DETACH PARTITION #{@other}.t_x_y",
          "ALTER TABLE #{@schema}.t ATTACH PARTITION #{@other}.t_x_y FOR VALUES IN ('y2')"
        ]
      ]

      answers =
        for reshape <- reshapes, _ <- 1..90, into: MapSet.new() do
          # The reshape runs once per shape: with no publication in the way.
          Postgrex.query!(db, "DROP PUBLICATION IF EXISTS #{@pub}", [])

          for sql <- reshape,
              not Process.get({:reshaped, sql}, false) do
            Postgrex.query!(db, sql, [])
            Process.put({:reshaped, sql}, true)
          end

          definition =
            random_definition.() <>
              " WITH (publish_via_partition_root = #{Enum.random([true, false])})"

          publish(db, definition)
          listed = listed_by_the_view(db)
          assert admitted(db) == listed, "disagreement for: CREATE PUBLICATION p #{definition}"
          listed
        end

      # Not vacuous: the random publications produced many different answers.
      assert MapSet.size(answers) > 40
    end

    for via_root <- [true, false] do
      test "tables ATTACHed after the publication was created " <>
             "(publish_via_partition_root = #{via_root})",
           %{db: db} do
        cols = "(id int NOT NULL, a text NOT NULL, b text NOT NULL, c text NOT NULL, note text)"

        for name <- ["late_listed", "late_plain"],
            do: Postgrex.query!(db, "CREATE TABLE #{@other}.#{name} #{cols}", [])

        Postgrex.query!(
          db,
          "CREATE TABLE #{@other}.late_parted #{cols} PARTITION BY LIST (c)",
          []
        )

        Postgrex.query!(
          db,
          "CREATE TABLE #{@schema}.late_parted_1 PARTITION OF #{@other}.late_parted " <>
            "FOR VALUES IN ('1')",
          []
        )

        # Listed while they were still standalone; `t` is NOT listed, `t_x` is.
        publish(
          db,
          "FOR TABLE #{@other}.late_listed, #{@other}.late_parted, #{@schema}.t_x " <>
            "WITH (publish_via_partition_root = #{unquote(via_root)})"
        )

        assert admitted(db) == listed_by_the_view(db)

        # late_listed under the UNLISTED root; late_plain (never listed) and
        # the listed partitioned table under the LISTED intermediate.
        for sql <- [
              "ALTER TABLE #{@schema}.t ATTACH PARTITION #{@other}.late_listed " <>
                "FOR VALUES IN ('late')",
              "ALTER TABLE #{@schema}.t_x ATTACH PARTITION #{@other}.late_plain " <>
                "FOR VALUES IN ('late')",
              "ALTER TABLE #{@schema}.t_x ATTACH PARTITION #{@other}.late_parted " <>
                "FOR VALUES IN ('parted')"
            ],
            do: Postgrex.query!(db, sql, [])

        listed = listed_by_the_view(db)
        assert {@other, "late_listed"} in listed
        assert admitted(db) == listed

        # And back out again.
        Postgrex.query!(
          db,
          "ALTER TABLE #{@schema}.t_x DETACH PARTITION #{@other}.late_parted",
          []
        )

        assert admitted(db) == listed_by_the_view(db)
      end
    end

    for {label, definition} <- [
          {"its schema", "FOR TABLES IN SCHEMA #{@schema}"},
          {"all tables", "FOR ALL TABLES"},
          {"its leaf alone", "FOR TABLE #{@schema}.u_leaf"}
        ],
        via_root <- [true, false] do
      test "an UNLOGGED partitioned root with a permanent leaf, published by #{label} " <>
             "(publish_via_partition_root = #{via_root})",
           %{db: db} do
        # PostgreSQL 18 no longer lets a partitioned table be unlogged.
        if server_version_num(db) < 180_000 do
          Postgrex.query!(
            db,
            "CREATE UNLOGGED TABLE #{@schema}.u_root (id int, a text) PARTITION BY LIST (a)",
            []
          )

          Postgrex.query!(
            db,
            "CREATE TABLE #{@schema}.u_leaf PARTITION OF #{@schema}.u_root FOR VALUES IN ('x')",
            []
          )

          publish(
            db,
            unquote(definition) <> " WITH (publish_via_partition_root = #{unquote(via_root)})"
          )

          assert admitted(db) == listed_by_the_view(db)

          # Asked on its own too, so the answer is not an artefact of the
          # batch it was asked in.
          expected = {@schema, "u_leaf"} in listed_by_the_view(db)

          assert match?({:ok, _}, Authorize.check(db, nil, @pub, [{@schema, "u_leaf"}])) ==
                   expected
        end
      end
    end
  end
end
