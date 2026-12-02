defmodule Bier.CLI.PoolConnectionFallbacksTest do
  @moduledoc """
  Issue #184: the standalone server opens two kinds of connection from one
  `db-uri` — the one that reads the in-database configuration at boot, and the
  pool that serves the API — and they resolved the URI differently.

  The read went through `Bier.CLI.Config.connection_opts/2`, which fills what
  the URI leaves out the way libpq does (the `PG*` environment variables, the
  user name as the database name). The pool got only the fields the URI spells
  out, and Bier's library defaults for the rest. So with
  `PGRST_DB_URI=postgresql://app:secret@db`, the configuration was read from
  database `app` and the API served from database `bier`.
  """
  use ExUnit.Case, async: true

  alias Bier.CLI.Config

  @fields [:hostname, :port, :database, :username, :password]

  # db-config=false keeps this a pure resolution test: nothing connects.
  defp env(extra), do: Map.merge(%{"BIER_STANDALONE" => "1", "PGRST_DB_CONFIG" => "false"}, extra)

  # Where the in-database configuration is read from.
  defp config_read_target(env) do
    {:ok, resolved} = Config.load(env, nil, %{})
    resolved |> Config.connection_opts(env) |> Keyword.take(@fields) |> Enum.sort()
  end

  # Where the pool of the instance the standalone server boots connects to.
  defp pool_target(env) do
    {:ok, {Bier, opts}} = Bier.Application.standalone_spec(env)
    conf = Bier.Config.new!(opts, Bier.schema())

    conf |> Map.take(@fields) |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Enum.sort()
  end

  test "a db-uri without a database name: both use the user name, as libpq does" do
    env = env(%{"PGRST_DB_URI" => "postgresql://app:secret@db.internal"})

    assert config_read_target(env)[:database] == "app"
    assert pool_target(env) == config_read_target(env)
  end

  test "the default db-uri: both take every field from the PG* variables" do
    env =
      env(%{
        "PGHOST" => "pg.internal",
        "PGPORT" => "6543",
        "PGDATABASE" => "shop",
        "PGUSER" => "api",
        "PGPASSWORD" => "secret"
      })

    assert config_read_target(env) ==
             Enum.sort(
               hostname: "pg.internal",
               port: 6543,
               database: "shop",
               username: "api",
               password: "secret"
             )

    assert pool_target(env) == config_read_target(env)
  end

  test "what the db-uri does spell out wins over the environment, for both" do
    env =
      env(%{
        "PGRST_DB_URI" => "postgresql://alice@db.example.com/shop",
        "PGHOST" => "ignored.internal",
        "PGDATABASE" => "ignored",
        "PGUSER" => "ignored",
        "PGPORT" => "6543",
        "PGPASSWORD" => "from-env"
      })

    assert pool_target(env) ==
             Enum.sort(
               hostname: "db.example.com",
               port: 6543,
               database: "shop",
               username: "alice",
               password: "from-env"
             )

    assert pool_target(env) == config_read_target(env)
  end

  test "a fully specified db-uri resolves as it always did" do
    env = env(%{"PGRST_DB_URI" => "postgresql://alice:secret@db.example.com:5433/shop"})

    assert pool_target(env) ==
             Enum.sort(
               hostname: "db.example.com",
               port: 5433,
               database: "shop",
               username: "alice",
               password: "secret"
             )
  end

  test "sslmode still reaches the pool" do
    env = env(%{"PGRST_DB_URI" => "postgresql://alice@db.example.com/shop?sslmode=require"})

    {:ok, {Bier, opts}} = Bier.Application.standalone_spec(env)
    assert opts[:ssl] == true
  end
end
