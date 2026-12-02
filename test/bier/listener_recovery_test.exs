defmodule Bier.ListenerRecoveryTest do
  @moduledoc """
  Issue #184: the API listener lives under the instance's `DynamicSupervisor`,
  while `Bier.HttpServerStarter` — the process that starts it — is a sibling.
  The instance supervisor restarts them independently, and each restart used to
  leave the instance broken:

    * a restarted `DynamicSupervisor` comes back with no children, so the
      instance had no API listener while `/live` and `/ready` still answered
      200 — until something restarted the whole instance;
    * a restarted `HttpServerStarter` tried to bind the port its previous
      incarnation's listener was still holding, failed, and crash-looped until
      the instance supervisor gave up.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Bier.TestPorts

  @moduletag :integration

  setup do
    port = TestPorts.free_port()
    name = :"listener_recovery_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(name: name, router: [port: port, scheme: :http], pool_size: 2)

    # `:temporary`, so an instance that dies stays dead and the test can tell.
    instance = start_supervised!({Bier, opts}, restart: :temporary)
    TestPorts.wait_until_listening(port)

    %{name: name, port: port, instance: instance}
  end

  defp whereis(name, role), do: GenServer.whereis(Bier.Registry.via(name, role))

  defp eventually(fun, attempts \\ 150) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition was not met within 3 seconds")
      true -> Process.sleep(20) && eventually(fun, attempts - 1)
    end
  end

  defp kill_and_await(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
  end

  defp listener_running?(name) do
    case whereis(name, DynamicSupervisor) do
      nil -> false
      pid -> match?(%{active: 1}, DynamicSupervisor.count_children(pid))
    end
  catch
    :exit, _reason -> false
  end

  test "the listener is started again after its DynamicSupervisor is restarted", ctx do
    listeners = whereis(ctx.name, DynamicSupervisor)

    capture_log(fn ->
      kill_and_await(listeners)

      eventually(fn ->
        whereis(ctx.name, DynamicSupervisor) not in [nil, listeners] and
          listener_running?(ctx.name)
      end)
    end)

    assert Process.alive?(ctx.instance)
    assert Req.get!("http://127.0.0.1:#{ctx.port}/", retry: false).status == 200
  end

  test "a restarted HttpServerStarter keeps the running listener", ctx do
    starter = whereis(ctx.name, Bier.HttpServerStarter)
    listeners = whereis(ctx.name, DynamicSupervisor)
    [{_id, listener, _type, _modules}] = DynamicSupervisor.which_children(listeners)

    capture_log(fn ->
      kill_and_await(starter)
      eventually(fn -> whereis(ctx.name, Bier.HttpServerStarter) not in [nil, starter] end)

      # Long enough for a crash loop to exhaust the supervisor's budget, had
      # the restarted process tried to bind the port again.
      Process.sleep(300)
    end)

    assert Process.alive?(ctx.instance)
    assert Process.alive?(whereis(ctx.name, Bier.HttpServerStarter))
    assert [{_id, ^listener, _type, _modules}] = DynamicSupervisor.which_children(listeners)
    assert Req.get!("http://127.0.0.1:#{ctx.port}/", retry: false).status == 200
  end
end
