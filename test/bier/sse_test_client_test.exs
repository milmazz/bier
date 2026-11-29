defmodule Bier.SSETestClientTest do
  @moduledoc """
  `Bier.SSETestClient.recv_until/4` must be able to fail (#151).

  It used to give up only when the socket went quiet for 3s. A stream with a
  short heartbeat is never quiet — every WAL test boots with
  `events_heartbeat_interval: 50` — so a frame that never arrives kept the
  loop reading keepalives until ExUnit's 60s test timeout, whose failure says
  nothing about what did arrive.
  """
  use ExUnit.Case, async: true

  alias Bier.SSETestClient

  # A server that accepts one connection and writes `: keepalive` every 20ms,
  # for as long as the test lives. Returns the connected client socket.
  defp heartbeat_only_stream do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    test = self()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listen)
      send(test, :accepted)
      beat(sock)
    end)

    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)
    assert_receive :accepted, 1_000
    sock
  end

  defp beat(sock) do
    case :gen_tcp.send(sock, ": keepalive\n\n") do
      :ok ->
        Process.sleep(20)
        beat(sock)

      {:error, _closed} ->
        :ok
    end
  end

  # Runs `fun` off the test process, so a `recv_until` that never returns
  # fails the test here instead of running into ExUnit's own timeout.
  defp flunk_message(within_ms, fun) do
    task =
      Task.async(fn ->
        try do
          {:returned, fun.()}
        rescue
          error in ExUnit.AssertionError -> {:flunked, error.message}
        end
      end)

    case Task.yield(task, within_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:flunked, message}} -> message
      {:ok, {:returned, value}} -> flunk("recv_until returned #{inspect(value)}")
      nil -> flunk("recv_until was still reading keepalives after #{within_ms}ms")
    end
  end

  test "a stream that only heartbeats makes recv_until give up, showing what arrived" do
    sock = heartbeat_only_stream()

    message = flunk_message(2_000, fn -> SSETestClient.recv_until(sock, "data: {", "", 300) end)

    assert message =~ ~s(waiting for "data: {", still not seen after 300ms)
    assert message =~ ": keepalive"
  end

  test "the deadline is overall, not per receive: it holds however often data arrives" do
    sock = heartbeat_only_stream()
    started = System.monotonic_time(:millisecond)

    flunk_message(2_000, fn -> SSETestClient.recv_until(sock, "never", "", 200) end)

    # Not before the deadline. No upper bound of its own: the 2s budget above
    # is what catches a hang, and a tighter one would only flake on a loaded
    # runner.
    assert System.monotonic_time(:millisecond) - started >= 200
  end

  test "a pattern already in the buffer returns at once, and a match ends the wait" do
    sock = heartbeat_only_stream()

    assert SSETestClient.recv_until(sock, "seen", "already seen") == "already seen"
    assert SSETestClient.recv_until(sock, ": keepalive") =~ ": keepalive"
  end

  test "a silent socket fails at the deadline with an empty buffer" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)

    message = flunk_message(2_000, fn -> SSETestClient.recv_until(sock, "data: {", "", 250) end)

    assert message =~ ~s(waiting for "data: {")
    assert message =~ ~s(got "")
  end
end
