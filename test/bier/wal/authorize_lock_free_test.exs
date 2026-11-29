defmodule Bier.Wal.AuthorizeLockFreeTest do
  @moduledoc """
  Subscribe-time authorization must not wait on relation locks (#164).

  `Bier.Wal.Authorize` used to decide publication membership by joining
  `pg_publication_tables`. That view opens every table it lists, so one
  `ACCESS EXCLUSIVE` lock on any published relation — a long `ALTER TABLE`,
  a `VACUUM FULL`, an `ATTACH`/`DETACH PARTITION` — held every
  `GET /events?table=…` request of the instance inside authorization, each
  one on an API pool connection, including requests for unrelated tables.

  Membership is now derived from the catalogs alone. Two things pin that:

    * with a published relation locked, authorization still answers
      promptly, for the locked relation and for an unrelated one;
    * the catalog rule lists exactly what `pg_publication_tables` lists, for
      each publication shape below — the view stays the definition, it is
      just not what runs per request. The comparison only speaks for the
      shapes it lists, on the PostgreSQL versions it runs on: a release that
      changes the view for one of them fails here, and one that adds a new
      kind of publication (as 19 did with `FOR ALL TABLES EXCEPT`) needs a
      shape added.

  PostgreSQL 15's view does not open the tables it lists, so there the lock
  tests (three direct, one over HTTP) pass against the old query too; from
  16 on they are what the fix is for.

  The fixture is the two-level tree `Bier.Wal.PartitionTest` uses, plus the
  relations the rule has to get right at its edges:

      orders            PARTITION BY LIST (region)
      ├── orders_eu     PARTITION BY RANGE (id)
      │   ├── orders_eu_low
      │   └── orders_eu_high
      ├── orders_us
      ├── orders_unlogged  (UNLOGGED partition of a permanent parent)
      └── orders_remote  (a partition living in the OTHER schema)
      plain              an ordinary table
      parent ← child     plain (non-partition) inheritance
      scratch            UNLOGGED — never publishable
      plain_view         a view — never publishable
      other.far          PARTITION BY LIST, whose only partition, far_here,
                         lives in the MAIN schema
  """

  # Publications are database-global and two cases lock a catalog: serial.
  use ExUnit.Case, async: false

  alias Bier.Wal.Authorize

  @schema "wal_authz_lockfree"
  @other "wal_authz_lockfree_other"
  @pub "wal_authz_lockfree_pub"

  # The server this run is against, asked once while the module compiles
  # (the suite's database is up by then: `mix test` loads the fixtures
  # first). The `EXCEPT` tests need PostgreSQL 19 and must show as SKIPPED
  # elsewhere — an `if` in the test body would report them green having
  # asserted nothing.
  {:ok, probe} =
    Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

  %{rows: [[server_version_num]]} =
    Postgrex.query!(probe, "SELECT current_setting('server_version_num')::int", [])

  GenServer.stop(probe)

  @needs_pg19 if server_version_num < 190_000,
                do: "FOR ALL TABLES EXCEPT needs PostgreSQL 19",
                else: false

  # How long a healthy authorization may take before the test calls it
  # blocked. The query is a handful of catalog lookups — milliseconds.
  @prompt_ms 3_000

  setup do
    {:ok, db} = connect()
    drop_all(db)

    for sql <- [
          "CREATE SCHEMA #{@schema}",
          "CREATE SCHEMA #{@other}",
          "CREATE TABLE #{@schema}.orders (id int NOT NULL, region text NOT NULL, note text, " <>
            "PRIMARY KEY (id, region)) PARTITION BY LIST (region)",
          "CREATE TABLE #{@schema}.orders_eu PARTITION OF #{@schema}.orders " <>
            "FOR VALUES IN ('eu') PARTITION BY RANGE (id)",
          "CREATE TABLE #{@schema}.orders_eu_low PARTITION OF #{@schema}.orders_eu " <>
            "FOR VALUES FROM (0) TO (1000)",
          "CREATE TABLE #{@schema}.orders_eu_high PARTITION OF #{@schema}.orders_eu " <>
            "FOR VALUES FROM (1000) TO (MAXVALUE)",
          "CREATE TABLE #{@schema}.orders_us PARTITION OF #{@schema}.orders FOR VALUES IN ('us')",
          # Unlogged under a permanent parent: PostgreSQL allows it, and the
          # view lists it whenever an ancestor is named (never on its own
          # schema's or FOR ALL TABLES' account).
          "CREATE UNLOGGED TABLE #{@schema}.orders_unlogged PARTITION OF #{@schema}.orders " <>
            "FOR VALUES IN ('unlogged')",
          "CREATE TABLE #{@other}.orders_remote PARTITION OF #{@schema}.orders " <>
            "FOR VALUES IN ('remote')",
          "CREATE TABLE #{@schema}.plain (id int PRIMARY KEY, note text)",
          "CREATE UNLOGGED TABLE #{@schema}.scratch (id int PRIMARY KEY)",
          "CREATE VIEW #{@schema}.plain_view AS SELECT * FROM #{@schema}.plain",
          "CREATE TABLE #{@other}.far (id int NOT NULL, region text NOT NULL) " <>
            "PARTITION BY LIST (region)",
          "CREATE TABLE #{@schema}.far_here PARTITION OF #{@other}.far FOR VALUES IN ('here')",
          "CREATE TABLE #{@schema}.parent (id int PRIMARY KEY, note text)",
          "CREATE TABLE #{@schema}.child () INHERITS (#{@schema}.parent)"
        ],
        do: Postgrex.query!(db, sql, [])

    on_exit(fn ->
      {:ok, cleanup} = connect()
      drop_all(cleanup)
    end)

    %{db: db}
  end

  defp connect,
    do: Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

  defp drop_all(db) do
    Postgrex.query!(db, "DROP PUBLICATION IF EXISTS #{@pub}", [])
    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@other} CASCADE", [])
    Postgrex.query!(db, "DROP SERVER IF EXISTS wal_authz_lockfree_srv CASCADE", [])
  end

  defp publish(db, definition) do
    Postgrex.query!(db, "DROP PUBLICATION IF EXISTS #{@pub}", [])
    Postgrex.query!(db, "CREATE PUBLICATION #{@pub} #{definition}", [])
  end

  # Holds `lock_sql` in an open transaction on a connection of its own.
  # `pool_size: 1`, so BEGIN and LOCK land on one session. Each test releases
  # it explicitly; a test that fails first releases it by exiting, which
  # takes the linked connection (and its transaction) down with it.
  defp hold_lock(lock_sql) do
    {:ok, locker} = connect()
    Postgrex.query!(locker, "BEGIN", [])
    Postgrex.query!(locker, lock_sql, [])
    locker
  end

  defp release(locker), do: Postgrex.query!(locker, "ROLLBACK", [])

  # Runs `fun` off the test process and fails if it has not answered within
  # `within` ms — the shape a lock wait takes.
  defp promptly(within \\ @prompt_ms, fun) do
    task = Task.async(fun)

    case Task.yield(task, within) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> flunk("authorization did not answer within #{within}ms — it is waiting on a lock")
    end
  end

  describe "with a published relation ACCESS EXCLUSIVE locked" do
    test "a partitioned root published via the root does not hold authorization", %{db: db} do
      publish(db, """
      FOR TABLE #{@schema}.orders, #{@schema}.plain WITH (publish_via_partition_root = true)
      """)

      locker = hold_lock("LOCK TABLE #{@schema}.orders IN ACCESS EXCLUSIVE MODE")

      # An unrelated table is not behind the lock at all...
      assert {:ok, cols} =
               promptly(fn -> Authorize.check(db, nil, @pub, [{@schema, "plain"}]) end)

      assert cols[{@schema, "plain"}] == MapSet.new(["id", "note"])

      # ...and the locked one is answered from the catalogs like any other:
      # the lock says nothing about whether the role may subscribe.
      assert {:ok, cols} =
               promptly(fn -> Authorize.check(db, nil, @pub, [{@schema, "orders"}]) end)

      assert cols[{@schema, "orders"}] == MapSet.new(["id", "region", "note"])

      # Its partitions stay refused, uniformly, lock or no lock.
      assert {:error, {:events_unknown_table, "#{@schema}.orders_us"}} ==
               promptly(fn -> Authorize.check(db, nil, @pub, [{@schema, "orders_us"}]) end)

      release(locker)
    end

    test "a locked leaf does not hold authorization either", %{db: db} do
      # Without publish_via_partition_root the view expands the root to its
      # leaves, opening each one.
      publish(db, "FOR TABLE #{@schema}.orders, #{@schema}.plain")
      locker = hold_lock("LOCK TABLE #{@schema}.orders_us IN ACCESS EXCLUSIVE MODE")

      assert {:ok, _cols} =
               promptly(fn -> Authorize.check(db, nil, @pub, [{@schema, "plain"}]) end)

      assert {:ok, cols} =
               promptly(fn -> Authorize.check(db, nil, @pub, [{@schema, "orders_us"}]) end)

      assert cols[{@schema, "orders_us"}] == MapSet.new(["id", "region", "note"])

      release(locker)
    end

    test "a locked ordinary table does not hold authorization", %{db: db} do
      publish(db, "FOR TABLE #{@schema}.plain, #{@schema}.orders_us")
      locker = hold_lock("LOCK TABLE #{@schema}.plain IN ACCESS EXCLUSIVE MODE")

      assert {:ok, _cols} =
               promptly(fn -> Authorize.check(db, nil, @pub, [{@schema, "orders_us"}]) end)

      assert {:ok, _cols} =
               promptly(fn -> Authorize.check(db, nil, @pub, [{@schema, "plain"}]) end)

      release(locker)
    end
  end

  describe "over HTTP" do
    @describetag :integration

    test "GET /events?table= answers while a published root is locked", %{db: db} do
      publish(db, """
      FOR TABLE #{@schema}.orders, #{@schema}.plain WITH (publish_via_partition_root = true)
      """)

      port = Bier.TestPorts.free_port()

      opts =
        Keyword.merge(Bier.ConformanceServer.base_opts(),
          name: :"wal_authz_lockfree_#{System.unique_integer([:positive])}",
          pool_size: 2,
          db_schemas: [@schema],
          db_channel_enabled: false,
          events_publication: @pub,
          # A short heartbeat, so the handlers of the sockets closed below
          # notice within milliseconds instead of holding the instance's
          # shutdown for a drain timeout.
          events_heartbeat_interval: 50,
          router: [port: port, scheme: :http]
        )

      start_supervised!({Bier, opts})
      Bier.TestPorts.wait_until_listening(port)
      # Let the consumer finish creating its slot first: slot creation waits
      # out every open transaction, and the lock below is held in one.
      wait_wal_streaming(db, opts[:name])

      locker = hold_lock("LOCK TABLE #{@schema}.orders IN ACCESS EXCLUSIVE MODE")

      # A request stuck in authorization has sent nothing yet — heartbeats
      # only start with the stream — so the socket stays silent and
      # `recv_until/3` gives up after its 3s receive timeout.
      for table <- ["plain", "orders"] do
        sock = Bier.SSETestClient.connect_sse(port, "/events?table=#{table}")
        assert Bier.SSETestClient.recv_until(sock, ": connected") =~ "200 OK"
        :gen_tcp.close(sock)
      end

      release(locker)
    end
  end

  describe "the catalog rule lists exactly what pg_publication_tables lists" do
    # The shapes #140 verified plus the rule's edge cases, each under both
    # publish_via_partition_root settings.
    shapes = [
      {"the root", "FOR TABLE #{@schema}.orders"},
      {"an intermediate level alone", "FOR TABLE #{@schema}.orders_eu"},
      {"root plus intermediate", "FOR TABLE #{@schema}.orders, #{@schema}.orders_eu"},
      {"a leaf alone", "FOR TABLE #{@schema}.orders_us"},
      {"a leaf plus its root", "FOR TABLE #{@schema}.orders_us, #{@schema}.orders"},
      {"a leaf plus its intermediate parent",
       "FOR TABLE #{@schema}.orders_eu_low, #{@schema}.orders_eu"},
      {"ordinary tables only", "FOR TABLE #{@schema}.plain"},
      # Plain inheritance is expanded when the publication is created: each
      # child gets its own pg_publication_rel row, unless ONLY is given.
      {"an inheritance parent, children included", "FOR TABLE #{@schema}.parent"},
      {"an inheritance parent ONLY", "FOR TABLE ONLY #{@schema}.parent"},
      {"entries with a column list and a row filter",
       "FOR TABLE #{@schema}.plain (id), #{@schema}.orders_us WHERE (id > 0)"},
      {"a schema whose partitioned root has a partition elsewhere",
       "FOR TABLES IN SCHEMA #{@schema}"},
      {"a schema holding a partition of a root elsewhere, and a root whose partition " <>
         "is elsewhere", "FOR TABLES IN SCHEMA #{@other}"},
      {"both schemas", "FOR TABLES IN SCHEMA #{@schema}, #{@other}"},
      {"a schema plus a table from the other",
       "FOR TABLES IN SCHEMA #{@other}, TABLE #{@schema}.orders_eu"},
      {"all tables", "FOR ALL TABLES"}
    ]

    for {label, definition} <- shapes, via_root <- [true, false] do
      test "#{label} (publish_via_partition_root = #{via_root})", %{db: db} do
        publish(
          db,
          unquote(definition) <> " WITH (publish_via_partition_root = #{unquote(via_root)})"
        )

        listed = listed_by_the_view(db)

        # Every shape publishes something in the fixture's two schemas, so an
        # empty answer on both sides would be a broken fixture, not agreement.
        refute listed == []
        assert admitted(db) == listed
      end
    end

    # PostgreSQL 19: a pg_publication_rel row can exclude its relation
    # (`prexcept`). A partition cannot be named in EXCEPT, only a table that
    # is not one — excluding a partitioned table excludes its whole tree.
    except_shapes = [
      {"an ordinary table", "#{@schema}.plain"},
      {"a partitioned root", "#{@schema}.orders"},
      {"an inheritance parent", "#{@schema}.parent"},
      {"several, across schemas", "#{@schema}.orders, #{@schema}.plain, #{@other}.far"}
    ]

    for {label, tables} <- except_shapes, via_root <- [true, false] do
      @tag skip: @needs_pg19
      test "all tables except #{label} (publish_via_partition_root = #{via_root})", %{db: db} do
        publish(
          db,
          "FOR ALL TABLES EXCEPT (TABLE #{unquote(tables)}) " <>
            "WITH (publish_via_partition_root = #{unquote(via_root)})"
        )

        listed = listed_by_the_view(db)
        refute listed == []
        assert admitted(db) == listed
      end
    end

    test "the comparison is not vacuous: the shapes disagree with each other", %{db: db} do
      publish(db, "FOR TABLE #{@schema}.orders WITH (publish_via_partition_root = true)")
      assert admitted(db) == [{@schema, "orders"}]

      publish(db, "FOR TABLE #{@schema}.orders WITH (publish_via_partition_root = false)")

      assert admitted(db) == [
               {@schema, "orders_eu_high"},
               {@schema, "orders_eu_low"},
               {@schema, "orders_unlogged"},
               {@schema, "orders_us"},
               {@other, "orders_remote"}
             ]
    end

    test "a foreign-table partition is listed by the view and stays refused", %{db: db} do
      # Without publish_via_partition_root the view lists every leaf of a
      # named partitioned table, foreign ones included — but a foreign table
      # has no WAL, so pgoutput never names it. `Authorize` admits only
      # ordinary and partitioned tables, as it did before #164. (The other
      # leaf that writes no WAL, an UNLOGGED partition, is listed by the view
      # and admitted with it: `orders_unlogged` in the comparisons above.)
      Postgrex.query!(db, "CREATE EXTENSION IF NOT EXISTS postgres_fdw", [])

      Postgrex.query!(
        db,
        "CREATE SERVER wal_authz_lockfree_srv FOREIGN DATA WRAPPER postgres_fdw",
        []
      )

      # Under `far`, not `orders`: a partitioned table with a primary key
      # cannot take a foreign partition.
      Postgrex.query!(
        db,
        "CREATE FOREIGN TABLE #{@schema}.far_foreign PARTITION OF #{@other}.far " <>
          "FOR VALUES IN ('foreign') SERVER wal_authz_lockfree_srv",
        []
      )

      publish(db, "FOR TABLE #{@other}.far")

      assert listed_by_the_view(db) == [{@schema, "far_foreign"}, {@schema, "far_here"}]
      assert admitted(db) == [{@schema, "far_here"}]
    end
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

  # Every table-like relation (r, p, v, m, f) in the two schemas, asked about
  # at once as the
  # superuser the suite connects as (every column visible, no RLS anywhere),
  # so publication membership is the only gate left.
  defp admitted(db) do
    %{rows: rows} =
      Postgrex.query!(
        db,
        "SELECT n.nspname, c.relname FROM pg_class c " <>
          "JOIN pg_namespace n ON n.oid = c.relnamespace " <>
          "WHERE n.nspname = ANY($1) AND c.relkind = ANY('{r,p,v,m,f}')",
        [[@schema, @other]]
      )

    candidates = Enum.map(rows, &List.to_tuple/1)
    db |> Authorize.columns(nil, @pub, candidates) |> Map.keys() |> Enum.sort()
  end

  defp listed_by_the_view(db) do
    %{rows: rows} =
      Postgrex.query!(
        db,
        "SELECT schemaname, tablename FROM pg_publication_tables " <>
          "WHERE pubname = $1 AND schemaname = ANY($2)",
        [@pub, [@schema, @other]]
      )

    rows |> Enum.map(&List.to_tuple/1) |> Enum.sort()
  end

  describe "the authorization query is bounded" do
    test "a query that cannot finish is cancelled by its own budget, not the client's",
         %{db: db} do
      publish(db, "FOR TABLE #{@schema}.plain")

      # The one kind of lock that still stops a catalog-only query: one on a
      # catalog it reads, which a `VACUUM FULL`, `CLUSTER` or `REINDEX` of
      # that catalog takes for real. It stands in for whatever would
      # otherwise pin an API pool connection until the client's own timeout.
      locker = hold_lock("LOCK TABLE pg_catalog.pg_publication_rel IN ACCESS EXCLUSIVE MODE")

      started = System.monotonic_time(:millisecond)

      error =
        promptly(9_000, fn ->
          assert_raise Postgrex.Error, fn ->
            Authorize.check(db, nil, @pub, [{@schema, "plain"}])
          end
        end)

      release(locker)

      assert %Postgrex.Error{postgres: %{code: :query_canceled}} = error
      # Well inside Postgrex's 15s default, which is what bounded it before.
      assert System.monotonic_time(:millisecond) - started < 8_000
    end

    test "the budget never raises a stricter statement_timeout the operator set", %{db: db} do
      publish(db, "FOR TABLE #{@schema}.plain")
      Postgrex.query!(db, "SET statement_timeout = '700ms'", [])
      locker = hold_lock("LOCK TABLE pg_catalog.pg_publication_rel IN ACCESS EXCLUSIVE MODE")

      started = System.monotonic_time(:millisecond)

      error =
        promptly(fn ->
          assert_raise Postgrex.Error, fn ->
            Authorize.check(db, nil, @pub, [{@schema, "plain"}])
          end
        end)

      release(locker)

      assert %Postgrex.Error{postgres: %{code: :query_canceled}} = error
      # Cancelled by the operator's 700ms, not held for the 5s budget.
      assert System.monotonic_time(:millisecond) - started < 2_500
    end
  end
end
