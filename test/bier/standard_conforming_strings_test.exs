defmodule Bier.StandardConformingStringsTest do
  @moduledoc """
  Issue #180: Bier writes some values into SQL as string literals
  (`Bier.QueryExecutor.pg_literal/1`), doubling single quotes and nothing else.
  That is only a correct literal while `standard_conforming_strings` is `on`:
  with it `off`, a backslash inside `'…'` starts an escape sequence. The
  setting is `on` by default, but a role or a database can be given another
  default, so the pool has to pin it per session, as it pins `timezone`.

  The role used here has its default set to `off`; a connection opened with the
  pool's own options must have it `on` regardless.
  """
  use ExUnit.Case, async: false

  @moduletag :integration

  @role "bier_scs_test_role"
  @password "bier_scs_test_password"

  defp superuser_opts do
    Bier.ConformanceServer.base_opts()
    |> Keyword.take([:hostname, :port, :database, :username, :password])
    |> Keyword.put(:pool_size, 1)
  end

  defp role_opts, do: Keyword.merge(superuser_opts(), username: @role, password: @password)

  # The server this run is against, asked once while the module compiles (as
  # `Bier.Wal.AuthorizeLockFreeTest` does). From PostgreSQL 19 on the setting
  # can no longer be turned `off` (it is a 0A000 error), so no role can carry
  # that default: the test that shows the role's default must report as
  # SKIPPED there, not pass having asserted nothing. The pool's own `on` is
  # still checked on every version.
  {:ok, probe} =
    Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

  %{rows: [[server_version_num]]} =
    Postgrex.query!(probe, "SELECT current_setting('server_version_num')::int", [])

  GenServer.stop(probe)

  @can_turn_off server_version_num < 190_000

  setup_all do
    {:ok, db} = Postgrex.start_link(superuser_opts())
    Postgrex.query!(db, "DROP ROLE IF EXISTS #{@role}", [])
    Postgrex.query!(db, "CREATE ROLE #{@role} LOGIN PASSWORD '#{@password}'", [])

    if @can_turn_off do
      Postgrex.query!(db, "ALTER ROLE #{@role} SET standard_conforming_strings = off", [])
    end

    GenServer.stop(db)

    superuser = superuser_opts()

    on_exit(fn ->
      {:ok, cleanup} = Postgrex.start_link(superuser)
      # Best effort: the next run's setup drops the role again before using it.
      _ = Postgrex.query(cleanup, "DROP ROLE IF EXISTS #{@role}", [])
      GenServer.stop(cleanup)
    end)

    :ok
  end

  defp show(conn), do: Postgrex.query!(conn, "SHOW standard_conforming_strings", []).rows

  @tag skip: not @can_turn_off && "standard_conforming_strings cannot be off on PostgreSQL 19+"
  test "the role's own default really is off" do
    conn = start_supervised!({Postgrex, role_opts()})

    assert show(conn) == [["off"]]
    # …and that changes what a quoted literal means: the two backslashes are
    # read as one escaped backslash.
    assert Postgrex.query!(conn, ~S"SELECT length('a\\b')", []).rows == [[3]]
  end

  test "a connection opened with the pool's options has it on" do
    conf =
      Bier.Config.new!(
        Keyword.merge(Bier.ConformanceServer.base_opts(),
          name: :"scs_#{System.unique_integer([:positive])}",
          username: @role,
          password: @password
        ),
        Bier.schema()
      )

    opts = conf |> Bier.postgrex_opts() |> Keyword.drop([:name]) |> Keyword.put(:pool_size, 1)
    conn = start_supervised!({Postgrex, opts})

    assert show(conn) == [["on"]]
    assert Postgrex.query!(conn, ~S"SELECT length('a\\b')", []).rows == [[4]]
  end
end
