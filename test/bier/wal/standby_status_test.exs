defmodule Bier.Wal.StandbyStatusTest do
  @moduledoc """
  Issue #185, on a live slot: the consumer has to confirm its position to
  PostgreSQL without waiting to be asked.

  It used to answer only a keepalive whose "reply requested" flag was set. The
  server sets that flag from `wal_sender_timeout` — after half of it (30
  seconds at the default) has passed without a reply, and never when the
  timeout is disabled. The keepalives it sends in between, to say "here is my
  end of WAL", went unanswered, so the slot's `confirmed_flush_lsn` stayed
  where it was and the WAL behind it could not be recycled.

  Each test writes WAL the feed has nothing to deliver from (the table is not
  published) and expects the slot to catch up with it well inside those 30
  seconds — in the second one with `wal_sender_timeout` disabled for the
  connecting role, where the server never asks at all.

  `Bier.Wal.ConsumerStatusTest` pins the messages themselves.
  """
  use ExUnit.Case, async: false

  import Bier.WalTestHelpers

  alias Bier.TestPorts

  @moduletag :integration

  @schema "wal_status_test"
  @pub "wal_status_pub"
  @role "bier_wal_status_role"
  @password "bier_wal_status_password"

  defp superuser_opts, do: Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1)

  setup do
    {:ok, db} = Postgrex.start_link(superuser_opts())

    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    Postgrex.query!(db, "CREATE SCHEMA #{@schema}", [])
    Postgrex.query!(db, "CREATE TABLE #{@schema}.published (id serial PRIMARY KEY)", [])
    Postgrex.query!(db, "CREATE TABLE #{@schema}.unpublished (id serial PRIMARY KEY)", [])
    Postgrex.query!(db, "DROP PUBLICATION IF EXISTS #{@pub}", [])
    Postgrex.query!(db, "CREATE PUBLICATION #{@pub} FOR TABLE #{@schema}.published", [])

    on_exit(fn ->
      {:ok, cleanup} = Postgrex.start_link(superuser_opts())
      Postgrex.query!(cleanup, "DROP PUBLICATION IF EXISTS #{@pub}", [])
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      # Best effort: the next run's setup drops the role again before using it.
      _ = Postgrex.query(cleanup, "DROP ROLE IF EXISTS #{@role}", [])
      GenServer.stop(cleanup)
    end)

    %{db: db}
  end

  defp boot(db, extra \\ []) do
    name = :"wal_status_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        pool_size: 2,
        db_schemas: [@schema],
        db_channel_enabled: false,
        events_publication: @pub,
        router: [port: TestPorts.free_port(), scheme: :http]
      )
      |> Keyword.merge(extra)

    start_supervised!({Bier, opts})
    wait_wal_streaming(db, name)
    name
  end

  # Has the instance's slot confirmed everything up to `lsn`?
  defp confirmed?(db, name, lsn) do
    %{rows: rows} =
      Postgrex.query!(
        db,
        """
        SELECT confirmed_flush_lsn >= $2::text::pg_lsn
        FROM pg_replication_slots
        WHERE slot_name LIKE $1 AND active
        """,
        ["bier_#{:erlang.phash2(name)}_%", lsn]
      )

    rows == [[true]]
  end

  @within_ms 20_000

  defp wait_until_confirmed(db, name, lsn, deadline) do
    cond do
      confirmed?(db, name, lsn) ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the slot had not confirmed #{lsn} after #{div(@within_ms, 1000)} seconds")

      true ->
        Process.sleep(250)
        wait_until_confirmed(db, name, lsn, deadline)
    end
  end

  # WAL the feed skips: nothing is delivered from it, so only a status update
  # can move the slot past it.
  defp assert_catches_up(db, name) do
    Postgrex.query!(
      db,
      "INSERT INTO #{@schema}.unpublished SELECT FROM generate_series(1, 100)",
      []
    )

    # Whether the slot is already there by the time anyone looks is a race the
    # consumer is supposed to win, so only the outcome is asserted: without a
    # status update the slot never gets past this position.
    %{rows: [[lsn]]} = Postgrex.query!(db, "SELECT pg_current_wal_flush_lsn()::text", [])

    wait_until_confirmed(db, name, lsn, System.monotonic_time(:millisecond) + @within_ms)
  end

  @tag timeout: 60_000
  test "the slot catches up with WAL it was not asked about", %{db: db} do
    %{rows: [[setting]]} = Postgrex.query!(db, "SHOW wal_sender_timeout", [])
    assert setting == "1min", "this test assumes the default wal_sender_timeout"

    assert_catches_up(db, boot(db))
  end

  # The case the issue is about: with the timeout disabled the server never
  # sets "reply requested", so a consumer that waits to be asked never reports.
  @tag timeout: 60_000
  test "and does so with wal_sender_timeout disabled for the connecting role", %{db: db} do
    Postgrex.query!(db, "DROP ROLE IF EXISTS #{@role}", [])
    Postgrex.query!(db, "CREATE ROLE #{@role} LOGIN REPLICATION PASSWORD '#{@password}'", [])
    Postgrex.query!(db, "ALTER ROLE #{@role} SET wal_sender_timeout = 0", [])
    Postgrex.query!(db, "GRANT USAGE ON SCHEMA #{@schema} TO #{@role}", [])
    Postgrex.query!(db, "GRANT SELECT ON ALL TABLES IN SCHEMA #{@schema} TO #{@role}", [])

    assert_catches_up(db, boot(db, username: @role, password: @password))
  end
end
