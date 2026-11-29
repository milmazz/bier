defmodule Bier.CLI.DbSettingsTest do
  # Creates/drops a dedicated login role in the shared Postgres cluster.
  use ExUnit.Case, async: false

  alias Bier.CLI.DbSettings

  @role "bier_db_settings_test_role"
  @password "bier_db_settings_pw"

  # Same PG* defaults as mix bier.fixtures.load: the suite's local/CI Postgres.
  defp base_pg_env do
    %{
      "PGHOST" => System.get_env("PGHOST") || "localhost",
      "PGPORT" => System.get_env("PGPORT") || "5432",
      "PGDATABASE" => System.get_env("PGDATABASE") || "bier_test",
      "PGUSER" => System.get_env("PGUSER") || System.get_env("USER") || "postgres"
    }
    |> then(fn env ->
      case System.get_env("PGPASSWORD") do
        nil -> env
        pw -> Map.put(env, "PGPASSWORD", pw)
      end
    end)
  end

  defp superuser_conn! do
    env = base_pg_env()

    start_supervised!(
      {Postgrex,
       hostname: env["PGHOST"],
       port: String.to_integer(env["PGPORT"]),
       database: env["PGDATABASE"],
       username: env["PGUSER"],
       password: env["PGPASSWORD"],
       pool_size: 1}
    )
  end

  setup do
    conn = superuser_conn!()
    Postgrex.query!(conn, "DROP ROLE IF EXISTS #{@role}", [])
    Postgrex.query!(conn, "CREATE ROLE #{@role} LOGIN PASSWORD '#{@password}'", [])
    on_exit_conn_cleanup()
    {:ok, conn: conn}
  end

  defp on_exit_conn_cleanup do
    env = base_pg_env()
    on_exit(fn -> drop_role(env) end)
  end

  # Best-effort teardown (#152). It runs in `on_exit`, after the test body has
  # already passed, on a fresh one-connection pool — and with the machine
  # saturated that pool may not have connected before DBConnection drops the
  # queued query as backpressure. A bare `query!` then failed a green test
  # over teardown. So: retry a dropped checkout for a while, and if the
  # connection never comes, say so and move on. Nothing is lost — `setup`
  # drops the role again before every test, and it is cluster-level state
  # the next run's `setup` would clear as well.
  #
  # The budget is checked between attempts, and one attempt blocks until the
  # pool drops it (4–6s with the default queue settings), so the worst case is
  # the budget plus one attempt — kept well inside the default 60s test
  # timeout, which also bounds each `on_exit` callback.
  @cleanup_budget_ms 20_000

  defp drop_role(env, budget_ms \\ @cleanup_budget_ms, pool_opts \\ []) do
    {:ok, conn} =
      Postgrex.start_link(
        [
          hostname: env["PGHOST"],
          port: String.to_integer(env["PGPORT"]),
          database: env["PGDATABASE"],
          username: env["PGUSER"],
          password: env["PGPASSWORD"],
          pool_size: 1
        ] ++ pool_opts
      )

    deadline = System.monotonic_time(:millisecond) + budget_ms

    try do
      drop_role_until(conn, deadline)
    after
      GenServer.stop(conn)
    end
  end

  defp drop_role_until(conn, deadline) do
    case Postgrex.query(conn, "DROP ROLE IF EXISTS #{@role}", []) do
      {:ok, _result} ->
        :ok

      # Only the pool's own "no connection yet / dropped from queue" is
      # retried and then tolerated. A real answer from the server (the role
      # still owns something, say) is a `Postgrex.Error` and still fails.
      {:error, %DBConnection.ConnectionError{} = error} ->
        if System.monotonic_time(:millisecond) < deadline do
          # A drop from the queue already took seconds; an error that comes
          # straight back (a disconnect mid-query) must not spin.
          Process.sleep(100)
          drop_role_until(conn, deadline)
        else
          # Plain stderr, not `IO.warn/2`: its "warning:" prefix reads like a
          # compiler diagnostic in CI output.
          IO.puts(
            :stderr,
            "DbSettingsTest teardown: could not connect to drop #{@role} " <>
              "(#{Exception.message(error)}). Harmless: the next setup drops it."
          )

          :ok
        end

      {:error, error} ->
        raise error
    end
  end

  # The role's env: the CLI connects with the default "postgresql://" db-uri,
  # so every connection field comes from the PG* fallbacks.
  defp role_env do
    base_pg_env()
    |> Map.put("PGUSER", @role)
    |> Map.put("PGPASSWORD", @password)
  end

  defp resolved(env) do
    {:ok, resolved} = Bier.CLI.Config.load(env, nil, %{})
    resolved
  end

  test "whitelisted pgrst.* role settings come back under their kebab keys", %{conn: conn} do
    Postgrex.query!(conn, "ALTER ROLE #{@role} SET pgrst.db_max_rows = '7'", [])
    Postgrex.query!(conn, "ALTER ROLE #{@role} SET pgrst.db_schemas = 'test, tenant1'", [])

    env = role_env()
    assert {:ok, db} = DbSettings.fetch(resolved(env), env)
    assert db == %{"db-max-rows" => "7", "db-schemas" => "test, tenant1"}
  end

  test "non-whitelisted settings are filtered by the query itself", %{conn: conn} do
    Postgrex.query!(conn, "ALTER ROLE #{@role} SET pgrst.server_port = 'ignored'", [])

    env = role_env()
    assert {:ok, db} = DbSettings.fetch(resolved(env), env)
    refute Map.has_key?(db, "server-port")
  end

  test "a database-specific setting beats the cluster-wide one", %{conn: conn} do
    db_name = base_pg_env()["PGDATABASE"]
    Postgrex.query!(conn, "ALTER ROLE #{@role} SET pgrst.db_max_rows = '7'", [])

    Postgrex.query!(
      conn,
      "ALTER ROLE #{@role} IN DATABASE #{db_name} SET pgrst.db_max_rows = '9'",
      []
    )

    env = role_env()
    assert {:ok, db} = DbSettings.fetch(resolved(env), env)
    assert db["db-max-rows"] == "9"
  end

  @tag capture_log: true
  test "an unreachable server reports an error instead of raising" do
    env = Map.put(role_env(), "PGPORT", "1")
    assert {:error, message} = DbSettings.fetch(resolved(env), env)
    assert is_binary(message)
  end

  # #152: the role cleanup runs in `on_exit`, after the test body has already
  # passed. With the machine saturated its fresh one-connection pool could
  # not connect before DBConnection dropped the queued query as backpressure
  # ("connection not available and request was dropped from queue"), and the
  # bare `query!` then failed a green test over teardown. A server that never
  # accepts a connection is a different cause with the same result — a pool
  # with no connection, and the same dropped-checkout error — and it is
  # deterministic.
  @tag capture_log: true
  test "the role cleanup never fails a test over a connection it could not get" do
    # A literal loopback address, so name resolution and address-family
    # fallback play no part in how long the refusal takes.
    env = base_pg_env() |> Map.put("PGHOST", "127.0.0.1") |> Map.put("PGPORT", "1")

    # A budget of 0: one dropped checkout, then give up — the retry loop is
    # the same code with more patience. The short queue settings only make
    # the pool drop that checkout in about half a second instead of 4–6s.
    quick_drop = [queue_target: 20, queue_interval: 100]

    notice =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert drop_role(env, 0, quick_drop) == :ok
      end)

    assert notice =~ "could not connect to drop #{@role}"
    assert notice =~ "dropped from queue"
  end
end
