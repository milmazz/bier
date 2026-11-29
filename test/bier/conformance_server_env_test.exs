defmodule Bier.ConformanceServerEnvTest do
  @moduledoc """
  The harness must connect where the fixtures were loaded (#165).

  `mix bier.fixtures.load` and `Bier.CliCase` have always read
  `PGHOST`/`PGPORT`/`PGDATABASE`; `Bier.ConformanceServer.base_opts/0` read
  only the user and password and hard-coded `localhost:5432/bier_test`. With
  any of the three set, the loader built the fixture chain in one database
  while every conformance instance — and every `test/bier/*` test booting
  from `base_opts/0` — connected to another, and two checkouts could never
  run the suite against separate servers or databases.
  """

  # Mutates the process environment: never alongside another test.
  use ExUnit.Case, async: false

  # Every variable a test here touches is saved and restored. `PGUSER` and
  # `PGPASSWORD` are read but never changed; add them here before a test
  # starts setting them.
  @vars ~w(PGHOST PGPORT PGDATABASE)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {var, value} <- saved do
        if value, do: System.put_env(var, value), else: System.delete_env(var)
      end
    end)

    :ok
  end

  defp connection(opts), do: Keyword.take(opts, [:hostname, :port, :database])

  test "base_opts/0 follows PGHOST, PGPORT and PGDATABASE" do
    System.put_env("PGHOST", "db.internal")
    System.put_env("PGPORT", "6543")
    System.put_env("PGDATABASE", "bier_other")

    assert connection(Bier.ConformanceServer.base_opts()) ==
             [hostname: "db.internal", port: 6543, database: "bier_other"]
  end

  test "base_opts/0 keeps today's defaults when none is set" do
    Enum.each(@vars, &System.delete_env/1)

    assert connection(Bier.ConformanceServer.base_opts()) ==
             [hostname: "localhost", port: 5432, database: "bier_test"]
  end

  test "base_opts/0 and the CLI cases' environment name the same database" do
    for env <- [
          %{},
          %{"PGHOST" => "db.internal", "PGPORT" => "6543", "PGDATABASE" => "bier_other"},
          # Exported but empty: both keep the empty string rather than falling
          # back to the default, so they still agree with each other. (The
          # loader uses the same expression; an empty name is not a usable
          # database, only a consistent answer.)
          %{"PGHOST" => "", "PGDATABASE" => ""}
        ] do
      Enum.each(@vars, &System.delete_env/1)
      System.put_env(env)

      opts = Bier.ConformanceServer.base_opts()
      cli = Bier.CliCase.base_pg_env()

      assert opts[:hostname] == cli["PGHOST"]
      assert opts[:port] == String.to_integer(cli["PGPORT"])
      assert opts[:database] == cli["PGDATABASE"]
      assert opts[:username] == cli["PGUSER"]
    end
  end
end
