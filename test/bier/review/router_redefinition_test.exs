defmodule Bier.Adversary2.RouterRedefinitionTest do
  @moduledoc """
  157e43b keeps the API listener across an HttpServerStarter restart and relies
  on `init/1` rebuilding `<name>.Router` in place. Each rebuild is a module
  redefinition. Does a long-lived connection (an SSE stream, whose call stack
  runs through the router module) survive two restarts in a row?
  """
  use ExUnit.Case, async: false

  import Bier.SSETestClient
  import ExUnit.CaptureLog

  alias Bier.TestPorts

  @moduletag :integration

  defp whereis(name, role), do: GenServer.whereis(Bier.Registry.via(name, role))

  defp restart_starter(name) do
    pid = whereis(name, Bier.HttpServerStarter)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
    wait_until(fn -> whereis(name, Bier.HttpServerStarter) not in [nil, pid] end)
  end

  test "an open SSE stream survives two HttpServerStarter restarts" do
    port = TestPorts.free_port()
    name = :"adv2_router_redef_#{System.unique_integer([:positive])}"

    opts =
      Keyword.merge(Bier.ConformanceServer.base_opts(),
        name: name,
        router: [port: port, scheme: :http],
        events_channels: ["events_it_chat"],
        events_heartbeat_interval: 5_000,
        pool_size: 2
      )

    start_supervised!({Bier, opts})
    TestPorts.wait_until_listening(port)

    sock = connect_sse(port, "/events?channel=events_it_chat")
    recv_until(sock, ": connected")
    wait_until(fn -> Bier.Events.Registry.subscriber_count(name, "events_it_chat") == 1 end)

    [{sub_pid, _}] = Registry.lookup(Bier.Events.Registry, {name, "events_it_chat"})
    sub_ref = Process.monitor(sub_pid)

    log =
      capture_log(fn ->
        restart_starter(name)
        restart_starter(name)
        restart_starter(name)
        Process.sleep(200)
      end)

    IO.puts("--- log ---\n" <> log)

    receive do
      {:DOWN, ^sub_ref, :process, ^sub_pid, reason} ->
        flunk("SSE connection process died after router rebuilds: #{inspect(reason)}")
    after
      0 -> :ok
    end

    wait_until_listener_connected(name)
    notify(name, "events_it_chat", "after-restarts")
    assert recv_until(sock, "data: after-restarts") =~ "after-restarts"
  end
end
