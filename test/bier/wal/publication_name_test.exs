defmodule Bier.Wal.PublicationNameTest do
  @moduledoc """
  Issue #185: `events_publication` has to name the same publication everywhere
  it is used.

  The boot check and the subscription check compare `pg_publication.pubname`
  with the configured name exactly. The replication stream, though, was asked
  for `publication_names '<name>'` with the name unquoted, and pgoutput reads
  that option as an identifier list: an unquoted name is folded to lower case,
  and whitespace ends it. So `events_publication: "BierEvents"` passed boot and
  authorized subscriptions against `"BierEvents"`, while the stream looked for
  `bierevents` — which either does not exist (the stream fails on the first
  change) or is a different publication with a different table set.

  Verified against a real server here rather than assumed: each case below
  failed before the name was quoted.
  """
  use ExUnit.Case, async: false

  import Bier.WalTestHelpers

  alias Bier.TestPorts

  @moduletag :integration

  @schema "wal_pubname_test"

  setup do
    {:ok, db} =
      Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

    Postgrex.query!(db, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    Postgrex.query!(db, "CREATE SCHEMA #{@schema}", [])
    Postgrex.query!(db, "CREATE TABLE #{@schema}.orders (id serial PRIMARY KEY, note text)", [])
    Postgrex.query!(db, "CREATE TABLE #{@schema}.other (id serial PRIMARY KEY, note text)", [])

    on_exit(fn ->
      {:ok, cleanup} =
        Postgrex.start_link(Keyword.put(Bier.ConformanceServer.base_opts(), :pool_size, 1))

      for pub <- publications(),
          do: Postgrex.query!(cleanup, ~s(DROP PUBLICATION IF EXISTS "#{pub}"), [])

      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
    end)

    for pub <- publications(),
        do: Postgrex.query!(db, ~s(DROP PUBLICATION IF EXISTS "#{pub}"), [])

    %{db: db}
  end

  defp publications,
    do: ["WalPubName_MixedCase", "wal pubname spaced", "WalPubName_Trap", "walpubname_trap"]

  defp create_publication(db, name, table),
    do: Postgrex.query!(db, ~s(CREATE PUBLICATION "#{name}" FOR TABLE #{@schema}.#{table}), [])

  defp boot(db, publication) do
    name = :"wal_pubname_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        pool_size: 2,
        db_schemas: [@schema],
        db_channel_enabled: false,
        events_publication: publication,
        router: [port: TestPorts.free_port(), scheme: :http]
      )

    start_supervised!({Bier, opts})
    wait_wal_streaming(db, name)
    name
  end

  defp insert(db, table, note),
    do: Postgrex.query!(db, "INSERT INTO #{@schema}.#{table} (note) VALUES ($1)", [note])

  for {label, publication} <- [
        {"upper-case letters", "WalPubName_MixedCase"},
        {"a space", "wal pubname spaced"}
      ] do
    test "a publication whose name has #{label} is the one streamed", %{db: db} do
      publication = unquote(publication)
      create_publication(db, publication, "orders")
      name = boot(db, publication)

      table = {@schema, "orders"}
      :ok = Bier.Events.Registry.register_table(name, table, nil)
      insert(db, "orders", "hello")

      assert_receive {:bier_wal_event, ^table, _cursor, %{kind: :insert, row: row}}, 5_000
      assert row["note"] == "hello"
    end
  end

  # The trap the issue describes: an older, unquoted publication whose name is
  # the lower-cased spelling of the configured one, with a different table
  # set. Boot and authorization look at the configured name; the stream must
  # too.
  test "a lower-case namesake with other tables is not streamed instead", %{db: db} do
    create_publication(db, "walpubname_trap", "other")
    create_publication(db, "WalPubName_Trap", "orders")
    name = boot(db, "WalPubName_Trap")

    orders = {@schema, "orders"}
    other = {@schema, "other"}
    :ok = Bier.Events.Registry.register_table(name, orders, nil)
    :ok = Bier.Events.Registry.register_table(name, other, nil)

    insert(db, "other", "only in the namesake")
    insert(db, "orders", "in the configured publication")

    assert_receive {:bier_wal_event, ^orders, _cursor, %{kind: :insert}}, 5_000
    refute_received {:bier_wal_event, ^other, _cursor, _event}
  end

  describe "the boot check's remediation" do
    defp validation_error(db, publication) do
      conf = struct!(Bier.Config, name: __MODULE__.Boot, events_publication: publication)

      assert_raise(ArgumentError, fn -> Bier.Wal.validate!(db, conf) end).message
    end

    test "says the name is matched exactly, and quotes it in the statement to run", %{db: db} do
      message = validation_error(db, "WalPubName_MixedCase")

      assert message =~ ~s(CREATE PUBLICATION "WalPubName_MixedCase")
      assert message =~ "exactly"
    end

    test "points at a publication that differs only in case", %{db: db} do
      create_publication(db, "walpubname_trap", "other")

      message = validation_error(db, "WalPubName_Trap")

      assert message =~ ~s("walpubname_trap")
      assert message =~ ~s(CREATE PUBLICATION "WalPubName_Trap")
    end

    test "names no other publication when none is close", %{db: db} do
      refute validation_error(db, "WalPubName_MixedCase") =~ "differs only in case"
    end
  end
end
