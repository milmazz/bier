defmodule Bier.Adversary2.PoolFallbacksAdversaryTest do
  @moduledoc """
  Probes of 060ee69 (`to_start_opts/2` now routes the pool through
  `connection_opts/2`) against libpq's real behaviour.
  """
  use ExUnit.Case, async: false

  alias Bier.CLI.Config

  defp env(extra), do: Map.merge(%{"BIER_STANDALONE" => "1", "PGRST_DB_CONFIG" => "false"}, extra)

  defp pool_opts(env) do
    {:ok, {Bier, opts}} = Bier.Application.standalone_spec(env)
    Bier.Config.new!(opts, Bier.schema())
  end

  # libpq: a PGHOST that starts with `/` is a Unix-socket directory. Postgrex
  # expresses that as `socket_dir:`; as `hostname:` it is a TCP host name.
  test "PGHOST naming a socket directory is not passed to the pool as a TCP host name" do
    conf = pool_opts(env(%{"PGHOST" => "/var/run/postgresql", "PGUSER" => "api"}))
    IO.puts("pool hostname => #{inspect(conf.hostname)}")
    refute conf.hostname == "/var/run/postgresql"
  end

  # libpq: PGSSLMODE applies when the URI names no sslmode.
  @tag skip: "milmazz/bier#193"
  test "PGSSLMODE=require makes the pool use TLS" do
    conf = pool_opts(env(%{"PGSSLMODE" => "require", "PGRST_DB_URI" => "postgresql://a@db/x"}))
    IO.puts("pool ssl => #{inspect(conf.ssl)}")
    assert conf.ssl != false
  end

  # Before 060ee69 the pool fell back to Bier's library defaults, which come
  # from the application environment (`config :bier, hostname: ...`). Now
  # connection_opts/2 always writes hostname/port, so that config is ignored.
  test "an application-env hostname still applies when db-uri names no host" do
    previous = Application.get_env(:bier, :hostname)
    Application.put_env(:bier, :hostname, "db.from-app-env")

    try do
      {:ok, resolved} = Config.load(env(%{}), nil, %{})
      opts = Config.to_start_opts(resolved, env(%{}))
      IO.puts("to_start_opts hostname => #{inspect(opts[:hostname])}")
      assert opts[:hostname] in [nil, "db.from-app-env"]
    after
      if previous,
        do: Application.put_env(:bier, :hostname, previous),
        else: Application.delete_env(:bier, :hostname)
    end
  end
end
