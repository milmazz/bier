defmodule Bier.Wal.BufferBinaryCopyTest do
  @moduledoc """
  Issue #185: a decoded event's values are sub-binaries of the socket read
  they arrived in, and the ring stored them as they were. One retained row
  therefore kept the whole read it came from alive: a quiet table on a busy
  stream could pin far more memory than its `events_buffer_size` rows are
  worth, which is what the guide's sizing note counts.

  Retained values are copied now, so an entry holds its own bytes and nothing
  else.
  """
  use ExUnit.Case, async: true

  alias Bier.Wal.Buffer

  @orders {"api", "orders"}

  defp relation(names) do
    %{
      oid: 1,
      schema: "api",
      table: "orders",
      replica_identity: :default,
      columns: Enum.map(names, &%{name: &1, type_oid: 25, type_mod: -1, key?: false})
    }
  end

  test "a retained event does not keep the read it was decoded from alive" do
    name = :"buffer_copy_#{System.unique_integer([:positive])}"
    conf = struct!(Bier.Config, name: name, events_buffer_size: 10)
    start_supervised!({Buffer, conf})
    gen = Buffer.new_generation(name)

    # One megabyte standing in for a socket read; the values and the column
    # name are slices of it, as the decoder's are.
    read = :binary.copy(<<"x">>, 1_048_576)
    long = binary_part(read, 0, 200)
    short = binary_part(read, 300, 10)
    column = binary_part(read, 400, 4)

    event = %{
      kind: :update,
      row: %{"note" => long, "tag" => short, column => nil},
      old: %{"note" => long},
      relation: relation(["note", "tag", column])
    }

    :ok =
      Buffer.append(name, [
        {{{0, 1}, 0}, @orders, %{event | row: Map.put(event.row, "n", "anchor")}}
      ])

    :ok = Buffer.append(name, [{{{0, 2}, 0}, @orders, event}])

    assert {:ok, [{_cursor, @orders, replayed}]} =
             Buffer.replay_after(name, [@orders], {{0, 1}, 0}, gen)

    assert replayed.row["note"] == long
    assert replayed.row["tag"] == short

    binaries =
      [replayed.row["note"], replayed.row["tag"], replayed.old["note"]] ++
        Map.keys(replayed.row) ++ Enum.map(replayed.relation.columns, & &1.name)

    for binary <- binaries do
      assert :binary.referenced_byte_size(binary) == byte_size(binary),
             "#{byte_size(binary)} retained bytes keep " <>
               "#{:binary.referenced_byte_size(binary)} alive"
    end
  end
end
