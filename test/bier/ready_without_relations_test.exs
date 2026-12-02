defmodule Bier.ReadyWithoutRelationsTest do
  @moduledoc """
  Issue #184: `/ready` must not depend on the exposed schemas holding a table
  or a view.

  An RPC-only API (a schema of functions and nothing else), or a fresh database
  before its migrations, loads its schema cache successfully and serves
  `/rpc/*`. Readiness used to be "the snapshot has at least one relation", so
  such an instance answered 503 on `/ready` for as long as it ran and never
  passed a Kubernetes readiness probe.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "ready_without_relations_test"

  setup_all do
    conn_opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    {:ok, db} = Postgrex.start_link(conn_opts)
    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    Postgrex.query!(db, "CREATE SCHEMA #{@schema}", [])

    Postgrex.query!(
      db,
      "CREATE FUNCTION #{@schema}.ping() RETURNS int LANGUAGE sql AS 'SELECT 42'",
      []
    )

    port = TestPorts.free_port()
    admin_port = TestPorts.free_port()
    name = :"ready_without_relations_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        router: [port: port, scheme: :http],
        admin_server_port: admin_port,
        pool_size: 2,
        db_schemas: [@schema],
        db_profile_default: nil,
        db_profile_schemas: nil
      )

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)
    TestPorts.wait_until_listening(admin_port)

    on_exit(fn ->
      if Process.alive?(pid), do: stop_instance(pid)
      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{name: name, api: "http://127.0.0.1:#{port}", admin: "http://127.0.0.1:#{admin_port}"}
  end

  test "the instance loaded a snapshot with no relations and serves its function", ctx do
    assert Bier.SchemaCache.relations(ctx.name) == %{}

    resp = Req.get!(ctx.api <> "/rpc/ping", retry: false)
    assert resp.status == 200
    assert resp.body == 42
  end

  test "GET /ready answers 200", ctx do
    assert Req.get!(ctx.admin <> "/ready", retry: false).status == 200
  end

  test "Bier.Health.ready?/1 and Bier.SchemaCache.loaded?/1 are true", ctx do
    assert Bier.SchemaCache.loaded?(ctx.name)
    assert Bier.Health.ready?(ctx.name)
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
