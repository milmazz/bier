defmodule Bier.BootWithoutDatabaseTest do
  @moduledoc """
  Issue #184: booting is fail-fast with respect to PostgreSQL, and documented
  as such. `Bier.start_link/1` loads the schema cache before it returns, so an
  unreachable database is an error from `start_link/1` — not an instance that
  comes up and answers 503 until the database appears, and not a background
  retry. The failure is logged as PostgREST's `PGRST002` envelope.

  This pins the documented behavior; it did not change with #184.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Bier.TestPorts

  @moduletag :integration

  test "start_link/1 fails, and says why, when nothing listens at the database address" do
    # A failed start_link/1 exits its (linked) caller along with the error.
    Process.flag(:trap_exit, true)

    api_port = TestPorts.free_port()

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: :"boot_without_database_#{System.unique_integer([:positive])}",
        router: [port: api_port, scheme: :http],
        # Reserved by the suite and bound by nothing: connection refused.
        port: TestPorts.free_port(),
        pool_size: 1
      )

    {result, log} = with_log(fn -> Bier.start_link(opts) end)

    assert {:error, {:shutdown, {:failed_to_start_child, Bier.HttpServerStarter, _reason}}} =
             result

    assert log =~ "PGRST002"
    assert log =~ "Could not query the database for the schema cache"

    # Nothing was left serving.
    assert {:error, :econnrefused} = :gen_tcp.connect(~c"127.0.0.1", api_port, [], 500)
  end
end
