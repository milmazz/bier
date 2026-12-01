defmodule Bier.TypeModifierCastTest do
  @moduledoc """
  A value is compared with, or assigned to, a column as the value the client
  sent — never as that value cut down to the column's type modifier (#177).

  Bier renders a typed value as `($n::text)::<type>`, and `<type>` was the
  column's `format_type(atttypid, atttypmod)`: `character varying(3)`,
  `numeric(10,2)`, `bit(3)`. An EXPLICIT cast to a type with a modifier coerces
  to the modifier — it truncates a string, rounds a number, drops bits — and
  never complains. So:

    * a filter compared against the coerced value: `code=eq.abcdef` on a
      `varchar(3)` column matched the row whose code is `abc`, and the same
      filter on a `DELETE` deleted it;
    * a write stored the coerced value: `{"code": "abcdef"}` was inserted as
      `abc` with a 201, where PostgREST — whose `json_to_recordset` applies the
      modifier through the type's input function — answers 400 `22001`.

  Casting to the type WITHOUT its modifier leaves the value alone: a comparison
  sees it as sent, and a write reaches the column through an assignment, which
  enforces the modifier and raises when it does not fit. Bare `character` and
  `bit` mean one character and one bit, so those two become `bpchar` and
  `varbit`.
  """
  use ExUnit.Case, async: false

  alias Bier.QueryExecutor
  alias Bier.TestPorts

  @moduletag :integration

  @schema "typmod_test"

  setup_all do
    base = Bier.ConformanceServer.base_opts()

    conn_opts =
      base
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    {:ok, db} = Postgrex.start_link(conn_opts)

    for sql <- [
          "DROP SCHEMA IF EXISTS #{@schema} CASCADE",
          "CREATE SCHEMA #{@schema}",
          """
          CREATE TABLE #{@schema}.items (
            id int PRIMARY KEY,
            code character varying(3),
            tag character(3),
            price numeric(10,2),
            small numeric(5,2),
            flags bit(3),
            at timestamp(0) without time zone,
            codes character varying(3)[]
          )
          """
        ] do
      Postgrex.query!(db, sql, [])
    end

    port = TestPorts.free_port()
    name = :"typmod_#{System.unique_integer([:positive])}"

    opts =
      Keyword.merge(base,
        name: name,
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: [@schema],
        db_tx_end: :commit
      )

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)

    on_exit(fn ->
      if Process.alive?(pid), do: stop_instance(pid)
      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{db: db, base: "http://127.0.0.1:#{port}"}
  end

  setup %{db: db} do
    Postgrex.query!(db, "TRUNCATE #{@schema}.items", [])

    Postgrex.query!(
      db,
      """
      INSERT INTO #{@schema}.items VALUES
        (1, 'abc', 'ab', 10.00, 1.50, B'101', '2026-01-01 00:00:01', '{abc,xyz}'),
        (2, 'xyz', 'xyz', 5.00, 2.50, B'010', '2026-06-01 00:00:00', '{xyz}')
      """,
      []
    )

    :ok
  end

  defp ids(db) do
    Postgrex.query!(db, "SELECT id FROM #{@schema}.items ORDER BY id", []).rows |> List.flatten()
  end

  defp code(db, id) do
    %{rows: [[code]]} =
      Postgrex.query!(db, "SELECT code FROM #{@schema}.items WHERE id = $1", [id])

    code
  end

  defp request!(method, url, opts \\ []) do
    Req.request!([method: method, url: url, retry: false, decode_body: false] ++ opts)
  end

  defp matching(base, filter) do
    [column, condition] = String.split(filter, "=", parts: 2)

    resp =
      request!(:get, base <> "/items",
        params: [{"select", "id"}, {"order", "id"}, {column, condition}]
      )

    assert resp.status == 200, "#{filter} got #{resp.status}: #{resp.body}"
    resp.body |> Bier.json_library().decode!() |> Enum.map(& &1["id"])
  end

  describe "a filter compares the value as sent" do
    test "an over-length string does not match its own prefix", %{base: base} do
      assert matching(base, "code=eq.abcdef") == []
      assert matching(base, "code=eq.abc") == [1]
      assert matching(base, "code=in.(abcdef,xyzzy)") == []
      assert matching(base, "code=in.(abc,xyzzy)") == [1]
      assert matching(base, "code=neq.abcdef") == [1, 2]
    end

    test "character(n) still compares blank-padded, and is not cut to one character",
         %{base: base} do
      assert matching(base, "tag=eq.ab") == [1]
      assert matching(base, "tag=eq.xyz") == [2]
      assert matching(base, "tag=eq.xyzz") == []
    end

    test "a number is not rounded to the column's scale", %{base: base} do
      # 9.999 as numeric(10,2) is 10.00, and nothing is greater than itself.
      assert matching(base, "price=gt.9.999") == [1]
      assert matching(base, "price=lt.5.001") == [2]
    end

    test "a number beyond the column's precision is a value, not an overflow", %{base: base} do
      assert matching(base, "small=lt.1000") == [1, 2]
    end

    test "a bit string longer than the column does not match its own prefix", %{base: base} do
      assert matching(base, "flags=eq.101") == [1]
      assert matching(base, "flags=eq.1011") == []
    end

    test "a timestamp is not rounded to the column's precision", %{base: base} do
      # 00:00:00.6 as timestamp(0) is 00:00:01, which row 1 is not after.
      assert matching(base, "at=lte.2026-01-01T00:00:00.6") == []
      assert matching(base, "at=gt.2026-01-01T00:00:00.6") == [1, 2]
    end

    test "array and quantifier forms too", %{base: base} do
      assert matching(base, "code=eq(any).{abcdef,zzz}") == []
      assert matching(base, "code=eq(any).{abc,zzz}") == [1]
      assert matching(base, "codes=cs.{abcdef}") == []
      assert matching(base, "codes=cs.{abc}") == [1]
    end

    test "so a DELETE cannot remove a row the client did not name", %{base: base, db: db} do
      resp = request!(:delete, base <> "/items?code=eq.abcdef")

      assert resp.status == 204
      assert ids(db) == [1, 2]
    end

    test "nor a PATCH update one", %{base: base, db: db} do
      resp = request!(:patch, base <> "/items?code=eq.abcdef", json: %{price: 0})

      assert resp.status in [204, 404], "got #{resp.status}: #{resp.body}"
      assert ids(db) == [1, 2]
      assert matching(base, "price=eq.0") == []
    end
  end

  describe "a write that does not fit the column is refused, not cut to fit" do
    defp assert_refused(resp, sqlstate) do
      assert resp.status == 400, "expected 400, got #{resp.status}: #{resp.body}"
      assert %{"code" => ^sqlstate} = Bier.json_library().decode!(resp.body)
    end

    test "an over-length string on INSERT is 22001", %{base: base, db: db} do
      resp = request!(:post, base <> "/items", json: %{id: 9, code: "abcdef"})

      assert_refused(resp, "22001")
      assert ids(db) == [1, 2]
    end

    test "and on UPDATE", %{base: base, db: db} do
      resp = request!(:patch, base <> "/items?id=eq.1", json: %{code: "abcdef"})

      assert_refused(resp, "22001")
      assert code(db, 1) == "abc"
    end

    test "character(n) too", %{base: base, db: db} do
      assert_refused(request!(:post, base <> "/items", json: %{id: 9, tag: "abcd"}), "22001")
      assert ids(db) == [1, 2]
    end

    test "a bit string of the wrong length is 22026, not truncated", %{base: base, db: db} do
      assert_refused(request!(:post, base <> "/items", json: %{id: 9, flags: "1011"}), "22026")
      assert ids(db) == [1, 2]
    end

    test "an array element too long for its column", %{base: base, db: db} do
      resp = request!(:post, base <> "/items", json: %{id: 9, codes: "{abcdef}"})

      assert_refused(resp, "22001")
      assert ids(db) == [1, 2]
    end

    test "what fits is still written, rounded and padded by the column itself",
         %{base: base, db: db} do
      resp =
        request!(:post, base <> "/items",
          json: %{id: 9, code: "ok", tag: "a", price: "1.239", flags: "110"},
          headers: [{"prefer", "return=representation"}]
        )

      assert resp.status == 201, "got #{resp.status}: #{resp.body}"

      assert [%{"code" => "ok", "tag" => "a  ", "price" => 1.24, "flags" => "110"}] =
               Bier.json_library().decode!(resp.body)

      assert ids(db) == [1, 2, 9]
    end
  end

  describe "unmodified_type/1" do
    test "drops the modifier, wherever it sits" do
      for {type, expected} <- [
            {"character varying(3)", "character varying"},
            {"numeric(10,2)", "numeric"},
            {"numeric(10,2)[]", "numeric[]"},
            {"timestamp(3) without time zone", "timestamp without time zone"},
            {"time(0) with time zone", "time with time zone"},
            {"bit varying(8)", "bit varying"},
            {"geometry(Point,4326)", "geometry"},
            {"public.geometry(Point,4326)[]", "public.geometry[]"}
          ] do
        assert QueryExecutor.unmodified_type(type) == expected
      end
    end

    test "bare character and bit mean length one, so they become bpchar and varbit" do
      assert QueryExecutor.unmodified_type("character(3)") == "bpchar"
      assert QueryExecutor.unmodified_type("character(3)[]") == "bpchar[]"
      assert QueryExecutor.unmodified_type("character") == "bpchar"
      assert QueryExecutor.unmodified_type("bit(3)") == "varbit"
      assert QueryExecutor.unmodified_type("bit(3)[]") == "varbit[]"
    end

    test "leaves everything else alone, including parentheses inside a quoted name" do
      for type <- [
            "text",
            "integer",
            "text[]",
            "character varying",
            "bit varying",
            ~s("char"),
            ~s|"my (odd) type"|,
            ~s(public."Bit"),
            "bitmap",
            "characters"
          ] do
        assert QueryExecutor.unmodified_type(type) == type
      end
    end
  end

  # The instance is linked to the process that started it, and that process is
  # gone by the time `on_exit` runs: the instance may be alive when asked and
  # already stopped when told to stop.
  defp stop_instance(pid) do
    Supervisor.stop(pid)
  catch
    :exit, _reason -> :ok
  end
end
