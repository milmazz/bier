defmodule Bier.Wal.BufferEpochTest do
  @moduledoc """
  Issue #185, the Buffer's side: a resume has to be refused, with an announced
  reset, when the cursor was issued on another timeline — even when its
  position is one this generation could serve.

  The generation and the floor could not catch that. The endpoint reads the
  current generation and hands it straight back, so the generation guard never
  fires for a returning client; and after a failover to a standby that was
  behind, the new generation's floor is LOWER than cursors issued before it.
  See `Bier.Wal.CursorEpochTest` for the cursor itself.
  """
  use ExUnit.Case, async: true

  alias Bier.Wal.Buffer

  @orders {"api", "orders"}

  defp start! do
    name = :"buffer_epoch_#{System.unique_integer([:positive])}"
    conf = struct!(Bier.Config, name: name, events_buffer_size: 10)
    start_supervised!({Buffer, conf})
    name
  end

  defp cursor(lo), do: {{0, lo}, 0}

  defp event(n) do
    relation = %{oid: 1, schema: "api", table: "orders", replica_identity: :default, columns: []}
    %{kind: :insert, n: n, relation: relation}
  end

  defp append(name, lo), do: Buffer.append(name, [{cursor(lo), @orders, event(lo)}])

  test "a generation remembers the timeline it was started on" do
    name = start!()

    Buffer.new_generation(name, 7)
    assert Buffer.epoch(name) == 7

    Buffer.new_generation(name)
    assert Buffer.epoch(name) == nil
  end

  # The scenario of the issue: positions 100.. were issued on timeline 1; the
  # database failed over to a standby that had only reached 40, and the new
  # history (timeline 2) reuses 50 and 60 for other changes.
  test "a cursor from before a failover resets although its position is retained" do
    name = start!()

    Buffer.new_generation(name, 1)
    for lo <- [100, 110], do: :ok = append(name, lo)

    gen = Buffer.new_generation(name, 2)
    for lo <- [50, 60], do: :ok = append(name, lo)

    # Position 55 on timeline 1 is not position 55 on timeline 2.
    assert Buffer.replay_after(name, [@orders], cursor(55), gen, 1) ==
             {:reset, "stream_restarted"}

    # The same position, issued on the current timeline, resumes.
    assert {:ok, [{_cursor, @orders, %{n: 60}}]} =
             Buffer.replay_after(name, [@orders], cursor(55), gen, 2)
  end

  test "a cursor that names no timeline resumes as it always did" do
    name = start!()
    gen = Buffer.new_generation(name, 2)
    for lo <- [50, 60], do: :ok = append(name, lo)

    assert {:ok, [{_cursor, @orders, %{n: 60}}]} =
             Buffer.replay_after(name, [@orders], cursor(50), gen, nil)

    assert {:ok, [{_cursor, @orders, %{n: 60}}]} =
             Buffer.replay_after(name, [@orders], cursor(50), gen)
  end

  test "a generation that does not know its timeline does not judge a cursor's" do
    name = start!()
    gen = Buffer.new_generation(name)
    for lo <- [50, 60], do: :ok = append(name, lo)

    assert {:ok, [{_cursor, @orders, %{n: 60}}]} =
             Buffer.replay_after(name, [@orders], cursor(50), gen, 1)
  end
end
