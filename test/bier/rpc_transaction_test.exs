defmodule Bier.RpcTransactionTest do
  @moduledoc """
  What a call's transaction does when the call is not allowed to stand (#175),
  and which calls and reads may write at all (#183).

  Upstream settles a call's outcome inside its transaction (`MainTx.hs`,
  `actionResult` for `CallReadPlan`): `optionalRollback`, then
  `failNotSingular`, then `failExceedsMaxAffectedPref`, each of which condemns
  the transaction. Bier ran the call, let it commit, and applied those rules to
  the response afterwards — so a client was told 406 or was never told
  anything, about writes that had already happened — and `db_tx_end: :rollback`
  was honored by mutations only.

  And upstream picks the transaction's mode in `Plan.hs` (`txMode`): read-only
  for every GET/HEAD and for a POST to a STABLE or IMMUTABLE routine. Bier did
  that for one of its two call paths; a `GET /rpc/<volatile function returning
  SETOF relation>` executed and committed.

  The instances here commit, unlike the conformance instances, so a write that
  does run is still there afterwards.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "rpc_tx_test"
  @singular "application/vnd.pgrst.object+json"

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
          "CREATE TABLE #{@schema}.jobs (id int PRIMARY KEY, name text)",
          # A VOLATILE routine returning SETOF <exposed relation>.
          """
          CREATE FUNCTION #{@schema}.add_jobs(n int) RETURNS SETOF #{@schema}.jobs
          LANGUAGE sql VOLATILE AS $$
            INSERT INTO #{@schema}.jobs
            SELECT g, 'job ' || g FROM generate_series(1, n) g RETURNING *
          $$
          """,
          # The same write behind an anonymous TABLE(...) return.
          """
          CREATE FUNCTION #{@schema}.add_jobs_table(n int) RETURNS TABLE(job_id int)
          LANGUAGE sql VOLATILE AS $$
            INSERT INTO #{@schema}.jobs
            SELECT g, 'job ' || g FROM generate_series(1, n) g RETURNING id
          $$
          """,
          """
          CREATE FUNCTION #{@schema}.add_one() RETURNS int LANGUAGE sql VOLATILE AS $$
            INSERT INTO #{@schema}.jobs VALUES (1, 'one') RETURNING id
          $$
          """,
          """
          CREATE FUNCTION #{@schema}.read_only_stable() RETURNS text
          LANGUAGE sql STABLE AS $$ SELECT current_setting('transaction_read_only') $$
          """,
          """
          CREATE FUNCTION #{@schema}.read_only_volatile() RETURNS text
          LANGUAGE sql VOLATILE AS $$ SELECT current_setting('transaction_read_only') $$
          """,
          """
          CREATE FUNCTION #{@schema}.read_only_setof() RETURNS SETOF #{@schema}.jobs
          LANGUAGE sql STABLE AS $$ SELECT 1, current_setting('transaction_read_only') $$
          """,
          "CREATE TABLE #{@schema}.stamps (id int PRIMARY KEY, at timestamptz)",
          "INSERT INTO #{@schema}.stamps VALUES (1, '2026-01-15 12:00:00+00')",
          """
          CREATE FUNCTION #{@schema}.list_stamps() RETURNS SETOF #{@schema}.stamps
          LANGUAGE sql STABLE AS $$ SELECT * FROM #{@schema}.stamps $$
          """,
          "CREATE VIEW #{@schema}.tx_mode AS " <>
            "SELECT current_setting('transaction_read_only') AS read_only",
          "GRANT USAGE ON SCHEMA #{@schema} TO postgrest_test_anonymous",
          "GRANT SELECT ON #{@schema}.tx_mode TO postgrest_test_anonymous"
        ] do
      Postgrex.query!(db, sql, [])
    end

    commit = start_instance!(base, "commit", db_tx_end: :commit)
    rollback = start_instance!(base, "rollback", db_tx_end: :rollback)

    auth =
      start_instance!(Bier.ConformanceServer.auth_opts(), "auth",
        db_tx_end: :commit,
        db_pre_request: nil
      )

    on_exit(fn ->
      for {pid, _base} <- [commit, rollback, auth], Process.alive?(pid), do: stop_instance(pid)
      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{db: db, commit: elem(commit, 1), rollback: elem(rollback, 1), auth: elem(auth, 1)}
  end

  defp start_instance!(base, label, overrides) do
    port = TestPorts.free_port()
    name = :"rpc_tx_#{label}_#{System.unique_integer([:positive])}"

    opts =
      Keyword.merge(
        base,
        [name: name, router: [port: port, scheme: :http], pool_size: 2, db_schemas: [@schema]] ++
          overrides
      )

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)
    {pid, "http://127.0.0.1:#{port}"}
  end

  setup %{db: db} do
    Postgrex.query!(db, "TRUNCATE #{@schema}.jobs", [])
    :ok
  end

  defp job_ids(db) do
    Postgrex.query!(db, "SELECT id FROM #{@schema}.jobs ORDER BY id", []).rows |> List.flatten()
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

  defp get!(base, path, headers \\ []) do
    Req.request!(
      method: :get,
      url: base <> path,
      headers: headers,
      retry: false,
      decode_body: false
    )
  end

  defp decode!(body), do: Bier.json_library().decode!(body)

  describe "a non-singular result under application/vnd.pgrst.object rolls the call back" do
    for function <- ["add_jobs", "add_jobs_table"] do
      test "#{function}: two rows are a 406, and nothing was written", %{commit: base, db: db} do
        resp = call!(base, unquote(function), %{n: 2}, [{"accept", @singular}])

        assert resp.status == 406, "got #{resp.status}: #{resp.body}"
        assert %{"code" => "PGRST116"} = decode!(resp.body)
        assert job_ids(db) == []
      end

      test "#{function}: exactly one row is the object, and it is written",
           %{commit: base, db: db} do
        resp = call!(base, unquote(function), %{n: 1}, [{"accept", @singular}])

        assert resp.status == 200, "got #{resp.status}: #{resp.body}"
        assert is_map(decode!(resp.body))
        assert job_ids(db) == [1]
      end
    end
  end

  describe "Prefer: handling=strict, max-affected=<n> on a set-returning call" do
    for function <- ["add_jobs", "add_jobs_table"] do
      test "#{function}: more rows than the cap is a 400 PGRST124, and nothing was written",
           %{commit: base, db: db} do
        resp =
          call!(base, unquote(function), %{n: 3}, [
            {"prefer", "handling=strict, max-affected=2"}
          ])

        assert resp.status == 400, "got #{resp.status}: #{resp.body}"

        assert %{"code" => "PGRST124", "details" => "The query affects 3 rows"} =
                 decode!(resp.body)

        assert job_ids(db) == []
      end

      test "#{function}: within the cap runs, and the preference is echoed",
           %{commit: base, db: db} do
        resp =
          call!(base, unquote(function), %{n: 2}, [
            {"prefer", "handling=strict, max-affected=2"}
          ])

        assert resp.status == 200, "got #{resp.status}: #{resp.body}"
        assert resp.headers["preference-applied"] == ["handling=strict, max-affected=2"]
        assert job_ids(db) == [1, 2]
      end
    end

    test "handling=lenient leaves the cap inert, and does not echo it", %{commit: base, db: db} do
      resp = call!(base, "add_jobs", %{n: 3}, [{"prefer", "handling=lenient, max-affected=2"}])

      assert resp.status == 200
      assert resp.headers["preference-applied"] == ["handling=lenient"]
      assert job_ids(db) == [1, 2, 3]
    end
  end

  describe "db_tx_end: :rollback" do
    test "rolls a scalar call back, after answering as if it had run", %{rollback: base, db: db} do
      resp = call!(base, "add_one", %{})

      assert resp.status == 200
      assert resp.body == "1"
      assert job_ids(db) == []
    end

    test "rolls a set-returning call back", %{rollback: base, db: db} do
      for function <- ["add_jobs", "add_jobs_table"] do
        resp = call!(base, function, %{n: 2})

        assert resp.status == 200, "#{function} got #{resp.status}: #{resp.body}"
        assert length(decode!(resp.body)) == 2
        assert job_ids(db) == []
      end
    end

    test "and :commit keeps it", %{commit: base, db: db} do
      assert call!(base, "add_one", %{}).status == 200
      assert job_ids(db) == [1]
    end
  end

  describe "GET and HEAD run read-only" do
    test "a VOLATILE routine returning SETOF relation cannot write on GET", %{
      commit: base,
      db: db
    } do
      resp = get!(base, "/rpc/add_jobs?n=1")

      assert resp.status == 405, "got #{resp.status}: #{resp.body}"
      assert %{"code" => "25006"} = decode!(resp.body)
      assert job_ids(db) == []
    end

    test "nor can one returning TABLE(...)", %{commit: base, db: db} do
      resp = get!(base, "/rpc/add_jobs_table?n=1")

      assert resp.status == 405, "got #{resp.status}: #{resp.body}"
      assert job_ids(db) == []
    end

    # `db-root-spec` makes the root a call to that routine, read-only like any
    # other `GET` call. With no auth configured it was an autocommitted
    # statement instead, and the routine's write stood.
    test "a VOLATILE db-root-spec routine cannot write on GET /", %{db: db} do
      {pid, base} =
        start_instance!(Bier.ConformanceServer.base_opts(), "root_spec",
          db_tx_end: :commit,
          db_root_spec: "add_one"
        )

      on_exit(fn -> if Process.alive?(pid), do: stop_instance(pid) end)

      resp = get!(base, "/")

      assert resp.status == 405, "got #{resp.status}: #{resp.body}"
      assert %{"code" => "25006"} = decode!(resp.body)
      assert job_ids(db) == []
    end

    test "a relation read under auth is read-only", %{auth: base} do
      resp = get!(base, "/tx_mode")

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert decode!(resp.body) == [%{"read_only" => "on"}]
    end
  end

  # `Prefer: timezone` was echoed in Preference-Applied on every call, but only
  # one of the two call paths set it in the transaction (#180).
  describe "Prefer: timezone on a call returning SETOF relation" do
    test "is applied, not just echoed", %{commit: base} do
      resp = get!(base, "/rpc/list_stamps", [{"prefer", "timezone=America/Los_Angeles"}])

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.headers["preference-applied"] == ["timezone=America/Los_Angeles"]
      assert [%{"at" => "2026-01-15T04:00:00-08:00"}] = decode!(resp.body)
    end

    test "and without it the session's zone stands", %{commit: base} do
      resp = get!(base, "/rpc/list_stamps")

      assert [%{"at" => at}] = decode!(resp.body)
      refute at =~ "-08:00"
    end
  end

  describe "POST picks the mode from the routine's volatility" do
    test "STABLE runs read-only", %{commit: base} do
      assert call!(base, "read_only_stable", %{}).body == ~s("on")
    end

    test "STABLE returning SETOF relation runs read-only", %{commit: base} do
      resp = call!(base, "read_only_setof", %{})

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert [%{"name" => "on"}] = decode!(resp.body)
    end

    test "VOLATILE runs read-write", %{commit: base} do
      assert call!(base, "read_only_volatile", %{}).body == ~s("off")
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
