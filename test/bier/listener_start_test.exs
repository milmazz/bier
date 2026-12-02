defmodule Bier.ListenerStartTest do
  @moduledoc """
  Issue #184: the API listener is part of booting, not something that happens
  after it.

  `Bier.HttpServerStarter` used to start Bandit from `handle_continue/2`, so
  `Bier.start_link/1` returned `{:ok, pid}` before the port was bound. A bind
  that could not succeed — the port already in use, a `server_host` that does
  not resolve — was then a crash loop inside a supervisor the host application
  had already been told was up, instead of an error from `start_link/1`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Bier.TestPorts

  @moduletag :integration

  defp opts(extra) do
    Bier.ConformanceServer.base_opts()
    |> Keyword.merge(name: :"listener_start_#{System.unique_integer([:positive])}", pool_size: 2)
    |> Keyword.merge(extra)
  end

  test "start_link/1 returns once the port accepts connections" do
    port = TestPorts.free_port()

    start_supervised!({Bier, opts(router: [port: port, scheme: :http])})

    # No waiting: the listener is up by the time start_link/1 has returned.
    assert {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [], 1_000)
    :gen_tcp.close(socket)
  end

  describe "a listener that cannot bind fails start_link/1" do
    setup do
      # A failed start_link/1 exits its (linked) caller along with the error.
      Process.flag(:trap_exit, true)
      :ok
    end

    test "the port is already in use" do
      port = TestPorts.free_port()
      {:ok, squatter} = :gen_tcp.listen(port, ip: {0, 0, 0, 0})
      on_exit(fn -> :gen_tcp.close(squatter) end)

      {result, _log} =
        with_log(fn -> Bier.start_link(opts(router: [port: port, scheme: :http])) end)

      assert {:error, reason} = result
      assert inspect(reason) =~ "eaddrinuse"
    end

    test "server_host does not resolve" do
      {result, _log} =
        with_log(fn ->
          Bier.start_link(
            opts(
              router: [port: TestPorts.free_port(), scheme: :http],
              server_host: "no-such-host.invalid"
            )
          )
        end)

      assert {:error, reason} = result
      assert inspect(reason) =~ "not a bindable address"
    end

    test "the unix socket path cannot be created" do
      {result, _log} =
        with_log(fn ->
          Bier.start_link(
            opts(
              router: [port: TestPorts.free_port(), scheme: :http],
              server_unix_socket: "/no/such/directory/bier.sock"
            )
          )
        end)

      assert {:error, _reason} = result
    end
  end
end
