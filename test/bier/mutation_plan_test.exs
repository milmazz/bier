defmodule Bier.MutationPlanTest do
  @moduledoc """
  A write requested with `Accept: application/vnd.pgrst.plan` must be explained,
  not executed.

  The plan media type is offered to writes as well as reads (with
  `db_plan_enabled`), and `Bier.Mutation` never looked at it: the statement ran
  and committed, and the response was the ordinary mutation response labelled
  as a plan. `DELETE /t` with a plan `Accept` deleted every row.

  The instance here commits (`db_tx_end: :commit`), unlike the conformance
  instances, so a write that does run is visible afterwards.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "mutation_plan_test"
  @plan "application/vnd.pgrst.plan+json"

  setup_all do
    conn_opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    {:ok, db} = Postgrex.start_link(conn_opts)
    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    Postgrex.query!(db, "CREATE SCHEMA #{@schema}", [])
    Postgrex.query!(db, "CREATE TABLE #{@schema}.t (id int PRIMARY KEY, name text)", [])

    port = TestPorts.free_port()
    name = :"mutation_plan_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: [@schema],
        db_plan_enabled: true,
        db_tx_end: :commit
      )

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)

    on_exit(fn ->
      if Process.alive?(pid), do: Supervisor.stop(pid)
      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{base: "http://localhost:#{port}", db: db}
  end

  setup %{db: db} do
    Postgrex.query!(db, "TRUNCATE #{@schema}.t", [])
    Postgrex.query!(db, "INSERT INTO #{@schema}.t VALUES (1, 'a'), (2, 'b'), (3, 'c')", [])
    :ok
  end

  defp rows(db) do
    Postgrex.query!(db, "SELECT id, name FROM #{@schema}.t ORDER BY id", []).rows
  end

  defp request!(method, url, opts \\ []) do
    Req.request!(
      [
        method: method,
        url: url,
        headers: [{"accept", @plan} | Keyword.get(opts, :headers, [])],
        retry: false,
        decode_body: false
      ] ++ Keyword.take(opts, [:json])
    )
  end

  defp assert_plan(resp) do
    assert resp.status == 200, "expected 200, got #{resp.status}: #{resp.body}"
    assert [content_type] = resp.headers["content-type"]
    assert content_type =~ "application/vnd.pgrst.plan+json"
    assert [%{"Plan" => plan}] = Bier.json_library().decode!(resp.body)
    plan
  end

  @unchanged [[1, "a"], [2, "b"], [3, "c"]]

  test "DELETE is explained, and deletes nothing", %{base: base, db: db} do
    resp = request!(:delete, base <> "/t")

    assert_plan(resp)
    assert rows(db) == @unchanged
  end

  test "DELETE with return=representation is explained too", %{base: base, db: db} do
    resp = request!(:delete, base <> "/t", headers: [{"prefer", "return=representation"}])

    assert_plan(resp)
    refute resp.body =~ ~s("name":"a")
    assert rows(db) == @unchanged
  end

  test "POST is explained, and inserts nothing", %{base: base, db: db} do
    resp = request!(:post, base <> "/t", json: %{id: 10, name: "new"})

    assert_plan(resp)
    assert rows(db) == @unchanged
  end

  test "PATCH is explained, and updates nothing", %{base: base, db: db} do
    resp = request!(:patch, base <> "/t?id=eq.1", json: %{name: "changed"})

    assert_plan(resp)
    assert rows(db) == @unchanged
  end

  test "PUT is explained, and upserts nothing", %{base: base, db: db} do
    resp = request!(:put, base <> "/t?id=eq.1", json: %{id: 1, name: "changed"})

    assert_plan(resp)
    assert rows(db) == @unchanged
  end

  test "the plan is the write's own: a ModifyTable node", %{base: base} do
    resp = request!(:delete, base <> "/t?id=eq.1")

    assert inspect(assert_plan(resp)) =~ "ModifyTable"
  end

  test "an ordinary write on the same instance still runs", %{base: base, db: db} do
    resp =
      Req.request!(method: :delete, url: base <> "/t?id=eq.3", retry: false, decode_body: false)

    assert resp.status == 204
    assert rows(db) == [[1, "a"], [2, "b"]]
  end
end
