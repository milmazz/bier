defmodule Bier.WalTestHelpers do
  @moduledoc """
  Replication-readiness and frame helpers shared by the WAL integration
  tests (#151).

  Each WAL test file used to carry its own copy, and they drifted once
  already: one copy scoped its readiness check to the instance's own slot
  while another matched ANY streaming walsender, so the previous test's dying
  connection could satisfy the next test's wait and its first insert was
  dropped by a slot that did not exist yet. One implementation, one scope.
  """

  alias Bier.SSETestClient

  @doc """
  The names of the replication slots the instance `name` currently has
  STREAMING, as a `MapSet`.

  Scoped by the `bier_<phash2(name)>_` prefix `Bier.Wal.Consumer` gives its
  slots, so a walsender belonging to another instance never counts — the
  previous test's, still listed while it shuts down, or a second instance a
  test runs alongside the first. Firing a mutation before the TARGET
  instance's slot is streaming loses the event for good (a temporary slot
  starts at the current LSN), and the test then hangs waiting for it.
  """
  @spec streaming_slots(term(), term()) :: MapSet.t(String.t())
  def streaming_slots(db, name) do
    %{rows: rows} =
      Postgrex.query!(
        db,
        """
        SELECT rs.slot_name FROM pg_stat_replication sr
        JOIN pg_replication_slots rs ON rs.active_pid = sr.pid
        WHERE rs.slot_name LIKE $1 AND sr.state = 'streaming'
        """,
        ["bier_#{:erlang.phash2(name)}_%"]
      )

    rows |> List.flatten() |> MapSet.new()
  end

  @doc "True when the instance `name` has a replication slot streaming."
  @spec wal_streaming?(term(), term()) :: boolean()
  def wal_streaming?(db, name), do: not Enum.empty?(streaming_slots(db, name))

  @doc """
  Polls until the instance `name` has a slot streaming, flunking after ~5s.

  500 retries, not `SSETestClient.wait_until/1`'s ~1s default: creating a
  LOGICAL slot has to reach a consistent decoding point, which waits for
  every in-flight transaction to finish. On a loaded CI runner — these
  suites boot an instance per test — that regularly exceeds a second, and
  the failure would be a bare "condition never became true" rather than
  anything pointing at slot creation.
  """
  @spec wait_wal_streaming(term(), term()) :: :ok
  def wait_wal_streaming(db, name),
    do: SSETestClient.wait_until(fn -> wal_streaming?(db, name) end, 500)

  @doc "Decodes the JSON payload of the LAST `data:` line in a raw SSE buffer."
  @spec decode_frame(String.t()) :: term()
  def decode_frame(raw),
    do:
      raw
      |> String.split("data: ")
      |> List.last()
      |> String.trim()
      |> Bier.json_library().decode!()
end
