defmodule Bier.Events.NotifyBacklogTest do
  @moduledoc """
  Issue #185: a `channel=` subscriber that reads slower than notifications
  arrive used to let them pile up in its connection process without limit —
  the guide said so. The mailbox guard that already bounded `table=` delivery
  is now applied to NOTIFY delivery too.

  The subscriber here stops reading while a burst lands, so the server's
  writes block once the socket buffers are full and the rest of the burst
  backs up in the mailbox. When the client reads again, the subscriber is over
  the mark and its stream is ended instead of worked through.
  """
  use ExUnit.Case, async: false

  alias Bier.SSETestClient
  alias Bier.TestPorts

  @moduletag :integration

  @channel "events_backlog"
  @burst 3_000
  # NOTIFY payloads are capped at 8000 bytes; big ones fill the socket fast.
  @payload_bytes 7_000

  setup do
    port = TestPorts.free_port()
    name = :"events_backlog_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        router: [port: port, scheme: :http],
        pool_size: 2,
        events_channels: [@channel],
        # A long enough silence to tell "the burst is over" from a keepalive.
        events_heartbeat_interval: 1_000,
        # The mark follows this setting (plus fixed headroom); keep it small so
        # a burst of a few thousand is far past it.
        events_max_tx_events: 1
      )

    start_supervised!({Bier, opts})
    TestPorts.wait_until_listening(port)
    SSETestClient.wait_until_listener_connected(name)

    handler = "notify-backlog-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:bier, :events, :subscribe, :stop],
      &__MODULE__.forward_stop/4,
      %{pid: self(), instance: name}
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    %{port: port, name: name, mark: Bier.Events.high_water_mark(Bier.Registry.config(name))}
  end

  # A captured module function, not a closure: telemetry logs a performance
  # note for every local handler it is given.
  @doc false
  def forward_stop(_event, measurements, metadata, %{pid: pid, instance: instance}) do
    if metadata.instance == instance, do: send(pid, {:stream_stopped, measurements, metadata})
  end

  # Reads until the response's chunked body ends, the peer closes, or the
  # socket goes quiet; returns which, and how many event frames arrived. Only
  # a short tail is kept between reads: the whole burst is ~20MB.
  defp read_to_end(sock, frames \\ 0, tail \\ "") do
    case :gen_tcp.recv(sock, 0, 500) do
      {:ok, data} ->
        buffer = tail <> data
        seen = length(:binary.matches(buffer, "event: #{@channel}\n"))
        frames = frames + seen

        if String.ends_with?(buffer, "\r\n0\r\n\r\n") do
          {:ended, frames}
        else
          # Long enough to hold a marker split across two reads, and never a
          # whole one (which would be counted twice).
          keep = min(byte_size(buffer), byte_size("event: #{@channel}\n") - 1)
          read_to_end(sock, frames, binary_part(buffer, byte_size(buffer) - keep, keep))
        end

      {:error, :closed} ->
        {:closed, frames}

      {:error, :timeout} ->
        {:quiet, frames}
    end
  end

  test "a subscriber that falls more than the mark behind is disconnected", ctx do
    assert ctx.mark < @burst

    {:ok, sock} =
      :gen_tcp.connect(~c"127.0.0.1", ctx.port, [:binary, active: false, recbuf: 4096], 1_000)

    on_exit(fn -> :gen_tcp.close(sock) end)

    :ok =
      :gen_tcp.send(
        sock,
        "GET /events?channel=#{@channel} HTTP/1.1\r\nhost: 127.0.0.1\r\n" <>
          "accept: text/event-stream\r\n\r\n"
      )

    SSETestClient.recv_until(sock, ": connected")

    SSETestClient.wait_until(fn ->
      Bier.Events.Registry.subscriber_count(ctx.name, @channel) == 1
    end)

    # One statement, one transaction: the whole burst is delivered at commit.
    # Distinct payloads, or PostgreSQL would collapse them into one.
    Postgrex.query!(
      Bier.Registry.via(ctx.name, Postgrex),
      "SELECT count(pg_notify($1, repeat('x', $2::int) || g::text)) " <>
        "FROM generate_series(1, $3::int) g",
      [@channel, @payload_bytes, @burst]
    )

    # Not reading yet: let the burst reach the subscriber and back up behind
    # a socket that no longer takes writes.
    [subscriber] =
      for {pid, _} <- Registry.lookup(Bier.Events.Registry, {ctx.name, @channel}), do: pid

    SSETestClient.wait_until(
      fn ->
        {:message_queue_len, queued} = Process.info(subscriber, :message_queue_len)
        queued > ctx.mark
      end,
      1_000
    )

    {how, frames} = read_to_end(sock)

    assert how in [:ended, :closed],
           "the stream was still open after #{frames} of #{@burst} frames"

    assert frames < @burst

    assert_receive {:stream_stopped, %{delivered: delivered}, %{reason: :overloaded}}, 5_000
    assert delivered == frames

    # Nothing of the abandoned burst is left behind in the connection process.
    assert Bier.Events.Registry.subscriber_count(ctx.name, @channel) == 0
  end
end
