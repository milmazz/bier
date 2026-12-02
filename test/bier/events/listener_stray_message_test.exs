defmodule Bier.Events.ListenerStrayMessageTest do
  @moduledoc """
  Issue #185: `Bier.Events.Listener` had no catch-all `handle_info/2`. It is a
  direct child of the instance supervisor, so a message it does not know — a
  late reply, a monitor signal, anything a library sends its caller — crashed
  it with a `FunctionClauseError`, dropped the LISTEN connection (and every
  notification sent until it was back) and spent the instance's restart budget.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @moduletag :integration

  test "a message the listener does not know is ignored" do
    opts =
      [
        name: :"events_listener_stray_#{System.unique_integer([:positive])}",
        events_channels: ["events_stray_chat"]
      ] ++ Bier.ConformanceServer.base_opts()

    conf = Bier.Config.new!(opts, Bier.schema())
    pid = start_supervised!({Bier.Events.Listener, conf})
    ref = Process.monitor(pid)

    log =
      capture_log(fn ->
        send(pid, :not_a_message_the_listener_knows)
        send(pid, {make_ref(), :a_late_reply})

        refute_receive {:DOWN, ^ref, :process, ^pid, _reason}, 300
      end)

    assert Process.alive?(pid)
    refute log =~ "FunctionClauseError"
  end
end
