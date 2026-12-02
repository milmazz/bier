defmodule Bier.Adversary.TypesTest do
  @moduledoc """
  Adversarial tests for how a request's value is cast to a column's type,
  changed in 4f22e51..a24779f: type names that need quoting (#180,
  `QueryExecutor.quote_type/1`) and type modifiers (#177,
  `QueryExecutor.unmodified_type/1`, `Mutation.type_cast/1`).

  The expected behaviour is PostgreSQL's, as PostgREST v16.6 reaches it: a
  filter value is an untyped literal compared with the column
  (`pgFmtFilter` / `unknownLiteral`, `SqlFragment.hs`), so it is read by the
  column type's input function with NO modifier applied; a written value goes
  through `json_to_recordset(...) AS _(col <type>)` (`fromJsonBodyF`), i.e.
  through the type's input function and an assignment, which enforces a length
  or a precision by raising rather than by cutting the value to fit.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "adv_types"
  @other "Adv Types Other"

  setup_all do
    base = Bier.ConformanceServer.base_opts()

    conn_opts =
      base
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    db = start_supervised!({Postgrex, conn_opts})

    for sql <- [
          "DROP SCHEMA IF EXISTS #{@schema} CASCADE",
          ~s|DROP SCHEMA IF EXISTS "#{@other}" CASCADE|,
          "CREATE SCHEMA #{@schema}",
          ~s|CREATE SCHEMA "#{@other}"|,
          ~s|CREATE TYPE #{@schema}."my-status" AS ENUM ('new', 'done', 'on hold')|,
          ~s|CREATE TYPE #{@schema}."dotted.name" AS ENUM ('a', 'b')|,
          ~s|CREATE TYPE #{@schema}."we""ird(3)" AS ENUM ('x', 'y')|,
          ~s|CREATE TYPE "#{@other}"."Odd Enum" AS ENUM ('one', 'two')|,
          ~s|CREATE DOMAIN "#{@other}"."Größe$" AS int CHECK (VALUE >= 0)|,
          """
          CREATE TABLE #{@schema}.jobs (
            id int PRIMARY KEY,
            status #{@schema}."my-status",
            statuses #{@schema}."my-status"[],
            dotted #{@schema}."dotted.name",
            weird #{@schema}."we""ird(3)",
            odd "#{@other}"."Odd Enum",
            odds "#{@other}"."Odd Enum"[],
            size "#{@other}"."Größe$",
            sizes "#{@other}"."Größe$"[]
          )
          """,
          # A table keyed by a column of a quoted type.
          ~s|CREATE TABLE #{@schema}.by_status (status #{@schema}."my-status" PRIMARY KEY, n int)|,
          """
          CREATE FUNCTION #{@schema}.status_text(s #{@schema}."my-status") RETURNS text
          LANGUAGE sql IMMUTABLE AS $$ SELECT s::text $$
          """,
          """
          CREATE FUNCTION #{@schema}.status_count(ss #{@schema}."my-status"[]) RETURNS int
          LANGUAGE sql IMMUTABLE AS $$ SELECT cardinality(ss) $$
          """,
          """
          CREATE FUNCTION #{@schema}.status_join(VARIADIC ss #{@schema}."my-status"[]) RETURNS text
          LANGUAGE sql IMMUTABLE AS $$ SELECT array_to_string(ss, '+') $$
          """,

          # Modifiers that live inside a domain, and ones `(…)` does not spell.
          "CREATE DOMAIN #{@schema}.code3 AS varchar(3)",
          "CREATE DOMAIN #{@schema}.price52 AS numeric(5,2)",
          """
          CREATE TABLE #{@schema}.goods (
            id int PRIMARY KEY,
            code #{@schema}.code3,
            price #{@schema}.price52,
            took interval hour,
            span interval day to second(0),
            at_s timestamp(0) with time zone,
            flag "char",
            tri character(3)[],
            amounts numeric(4,2)[]
          )
          """
        ] do
      Postgrex.query!(db, sql, [])
    end

    port = TestPorts.free_port()

    opts =
      Keyword.merge(base,
        name: :"adv_types_#{System.unique_integer([:positive])}",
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
      Postgrex.query!(cleanup, ~s|DROP SCHEMA IF EXISTS "#{@other}" CASCADE|, [])
      GenServer.stop(cleanup)
    end)

    %{base: "http://127.0.0.1:#{port}", db: db}
  end

  setup %{db: db} do
    for sql <- [
          "TRUNCATE #{@schema}.jobs, #{@schema}.by_status, #{@schema}.goods",
          """
          INSERT INTO #{@schema}.jobs VALUES
            (1, 'new', '{new}', 'a', 'x', 'one', '{one}', 3, '{3}'),
            (2, 'done', '{new,done}', 'b', 'y', 'two', '{one,two}', 5, '{3,5}'),
            (3, 'on hold', '{"on hold"}', NULL, NULL, NULL, NULL, NULL, NULL)
          """,
          "INSERT INTO #{@schema}.by_status VALUES ('new', 1)",
          """
          INSERT INTO #{@schema}.goods VALUES
            (1, 'abc', 10.00, '02:00:00', '1 day 00:00:01', '2026-01-01 00:00:01+00', 'a', '{abc}', '{1.23}')
          """
        ] do
      Postgrex.query!(db, sql, [])
    end

    :ok
  end

  defp request!(method, url, opts \\ []) do
    Req.request!([method: method, url: url, retry: false, decode_body: false] ++ opts)
  end

  # `params` for values a request target cannot carry raw.
  defp ids(base, path, params) do
    resp = request!(:get, base <> path, params: [{"select", "id"}, {"order", "id"} | params])
    assert resp.status == 200, "#{inspect(params)}: got #{resp.status}: #{resp.body}"
    Enum.map(Bier.json_library().decode!(resp.body), & &1["id"])
  end

  defp json(resp), do: Bier.json_library().decode!(resp.body)

  defp status!(resp, status) do
    assert resp.status == status, "got #{resp.status}: #{resp.body}"
    resp
  end

  defp count(db, table, where) do
    %{rows: [[n]]} =
      Postgrex.query!(db, "SELECT count(*) FROM #{@schema}.#{table} WHERE #{where}", [])

    n
  end

  describe "a column whose type name needs quoting" do
    test "a quoted enum, with every kind of operator", %{base: base} do
      assert ids(base, "/jobs", [{"status", "eq.done"}]) == [2]
      assert ids(base, "/jobs", [{"status", "eq.on hold"}]) == [3]
      assert ids(base, "/jobs", [{"status", "neq.new"}]) == [2, 3]
      assert ids(base, "/jobs", [{"status", ~s|in.(new,"on hold")|}]) == [1, 3]
      assert ids(base, "/jobs", [{"status", "not.in.(new)"}]) == [2, 3]
      assert ids(base, "/jobs", [{"status", ~s|eq(any).{new,"on hold"}|}]) == [1, 3]
      assert ids(base, "/jobs", [{"status", "gt.new"}]) == [2, 3]
      assert ids(base, "/jobs", [{"status", "is.null"}]) == []
      assert ids(base, "/jobs", [{"status", "isdistinct.new"}]) == [2, 3]
      assert ids(base, "/jobs", [{"or", "(status.eq.new,status.eq.done)"}]) == [1, 2]
    end

    test "an array of a quoted enum", %{base: base} do
      assert ids(base, "/jobs", [{"statuses", "cs.{new}"}]) == [1, 2]
      assert ids(base, "/jobs", [{"statuses", "cs.{new,done}"}]) == [2]
      assert ids(base, "/jobs", [{"statuses", "cd.{new,done}"}]) == [1, 2]
      assert ids(base, "/jobs", [{"statuses", "ov.{done}"}]) == [2]
      assert ids(base, "/jobs", [{"statuses", "eq.{new,done}"}]) == [2]
      assert ids(base, "/jobs", [{"statuses", ~s|eq.{"on hold"}|}]) == [3]
      assert ids(base, "/jobs", [{"statuses", ~s|in.("{new}","{new,done}")|}]) == [1, 2]
    end

    test "a name with a dot, and one with a quote and parentheses", %{base: base} do
      assert ids(base, "/jobs", [{"dotted", "eq.b"}]) == [2]
      assert ids(base, "/jobs", [{"dotted", "in.(a,b)"}]) == [1, 2]
      assert ids(base, "/jobs", [{"weird", "eq.y"}]) == [2]
      assert ids(base, "/jobs", [{"weird", "eq(any).{x,y}"}]) == [1, 2]
    end

    test "a type of another schema whose name is quoted too", %{base: base} do
      assert ids(base, "/jobs", [{"odd", "eq.two"}]) == [2]
      assert ids(base, "/jobs", [{"odd", "in.(one,two)"}]) == [1, 2]
      assert ids(base, "/jobs", [{"odds", "cs.{two}"}]) == [2]
      assert ids(base, "/jobs", [{"odd", "eq(any).{one,two}"}]) == [1, 2]
    end

    test "a domain of another schema, and an array of it", %{base: base} do
      assert ids(base, "/jobs", [{"size", "gt.4"}]) == [2]
      assert ids(base, "/jobs", [{"size", "in.(3,5)"}]) == [1, 2]
      assert ids(base, "/jobs", [{"size", "eq(any).{3,5}"}]) == [1, 2]
      assert ids(base, "/jobs", [{"sizes", "cs.{5}"}]) == [2]
      assert ids(base, "/jobs", [{"sizes", "eq.{3,5}"}]) == [2]
    end

    test "a value outside a domain's CHECK is compared, not refused", %{base: base} do
      # A comparison value is cast to the domain's base type
      # (`QueryExecutor.value_type/1`), as upstream's untyped parameter is: the
      # domain's constraint is about what may be stored, not what may be asked.
      assert ids(base, "/jobs", [{"size", "eq.-1"}]) == []
    end

    test "a value the type refuses is PostgreSQL's error", %{base: base} do
      for params <- [
            [{"status", "eq.nope"}],
            [{"statuses", "cs.{nope}"}],
            [{"odd", "in.(one,nope)"}],
            [{"size", "eq.abc"}]
          ] do
        resp = request!(:get, base <> "/jobs", params: params)

        assert resp.status == 400, "#{inspect(params)}: got #{resp.status}: #{resp.body}"
        assert json(resp)["code"] in ["22P02", "23514"]
      end
    end

    test "is written, by POST, PATCH, PUT and an upsert on such a key", %{base: base, db: db} do
      # arrays as PostgreSQL's own literal: a JSON array for an array column is
      # another matter, tested with the writes
      row = %{
        id: 4,
        status: "on hold",
        statuses: ~s|{new,"on hold"}|,
        dotted: "a",
        weird: "y",
        odd: "two",
        odds: "{two}",
        size: 9,
        sizes: "{1,2}"
      }

      resp =
        request!(:post, base <> "/jobs",
          json: row,
          headers: [{"prefer", "return=representation"}]
        )

      status!(resp, 201)

      assert json(resp) == [
               %{
                 "id" => 4,
                 "status" => "on hold",
                 "statuses" => ["new", "on hold"],
                 "dotted" => "a",
                 "weird" => "y",
                 "odd" => "two",
                 "odds" => ["two"],
                 "size" => 9,
                 "sizes" => [1, 2]
               }
             ]

      resp =
        request!(:patch, base <> "/jobs",
          json: %{statuses: "{done}", odds: "{one,two}", sizes: nil},
          params: [{"status", "eq.on hold"}, {"id", "eq.4"}]
        )

      status!(resp, 204)
      assert count(db, "jobs", "id = 4 AND statuses = '{done}' AND cardinality(odds) = 2") == 1

      status!(
        request!(:put, base <> "/by_status?status=eq.done", json: %{status: "done", n: 2}),
        204
      )

      resp =
        request!(:post, base <> "/by_status",
          json: [%{status: "new", n: 10}, %{status: "on hold", n: 3}],
          headers: [{"prefer", "resolution=merge-duplicates, return=headers-only"}]
        )

      status!(resp, 201)
      assert count(db, "by_status", "true") == 3
      assert count(db, "by_status", "status = 'new' AND n = 10") == 1

      resp =
        request!(:post, base <> "/by_status",
          json: %{status: "on hold", n: 4},
          headers: [{"prefer", "return=headers-only"}]
        )

      assert json(status!(resp, 409))["code"] == "23505"

      resp = request!(:delete, base <> "/by_status", params: [{"status", "eq.on hold"}])
      status!(resp, 204)
      assert count(db, "by_status", "true") == 2
    end

    test "is a routine's parameter", %{base: base} do
      call = fn name, args -> request!(:post, base <> "/rpc/" <> name, json: args) end

      assert json(status!(call.("status_text", %{s: "on hold"}), 200)) == "on hold"
      assert json(status!(call.("status_count", %{ss: ["new", "on hold"]}), 200)) == 2
      assert json(status!(call.("status_count", %{ss: "{new,done}"}), 200)) == 2
      assert json(status!(call.("status_join", %{ss: ["new", "on hold"]}), 200)) == "new+on hold"

      resp = request!(:get, base <> "/rpc/status_join?ss=new&ss=done")
      assert json(status!(resp, 200)) == "new+done"

      assert json(status!(call.("status_text", %{s: "nope"}), 400))["code"] == "22P02"
    end
  end

  describe "a modifier that lives inside a domain" do
    # CREATE DOMAIN code3 AS varchar(3): an explicit cast to the domain cuts the
    # value to three characters, exactly as a cast to varchar(3) does.
    test "a filter does not match the prefix of an over-length value", %{base: base} do
      assert ids(base, "/goods", [{"code", "eq.abcdef"}]) == []
      assert ids(base, "/goods", [{"code", "in.(abcdef,xyz)"}]) == []
      assert ids(base, "/goods", [{"code", "eq.abc"}]) == [1]
    end

    test "a number is not rounded to the domain's scale, nor an overflow", %{base: base} do
      # 9.999 is below 10.00: `price > 9.999` keeps the row; rounded to 10.00
      # it would drop it.
      assert ids(base, "/goods", [{"price", "gt.9.999"}]) == [1]
      assert ids(base, "/goods", [{"price", "lt.100000"}]) == [1]
    end

    test "so a PATCH cannot reach a row the client did not name", %{base: base, db: db} do
      resp = request!(:patch, base <> "/goods?code=eq.abcdef", json: %{flag: "z"})
      assert resp.status == 204, "got #{resp.status}: #{resp.body}"

      assert count(db, "goods", "flag = 'z'") == 0,
             "PATCH /goods?code=eq.abcdef updated the row whose code is 'abc'"
    end

    test "nor a DELETE", %{base: base, db: db} do
      resp = request!(:delete, base <> "/goods?code=eq.abcdef")
      assert resp.status == 204, "got #{resp.status}: #{resp.body}"

      assert count(db, "goods", "code = 'abc'") == 1,
             "DELETE /goods?code=eq.abcdef deleted the row whose code is 'abc'"
    end

    test "an over-length string is refused on INSERT, not cut to fit", %{base: base, db: db} do
      resp = request!(:post, base <> "/goods", json: %{id: 2, code: "abcdef"})

      stored =
        Postgrex.query!(db, "SELECT code::text FROM #{@schema}.goods WHERE id = 2", []).rows

      assert {resp.status, stored} == {400, []},
             "POST {code: \"abcdef\"} answered #{resp.status} #{resp.body} and stored #{inspect(stored)}"

      assert json(resp)["code"] == "22001"
    end

    test "an over-length string is refused on UPDATE, not cut to fit", %{base: base, db: db} do
      Postgrex.query!(db, "UPDATE #{@schema}.goods SET code = 'zzz' WHERE id = 1", [])
      resp = request!(:patch, base <> "/goods?id=eq.1", json: %{code: "abcdef"})

      stored =
        Postgrex.query!(db, "SELECT code::text FROM #{@schema}.goods WHERE id = 1", []).rows

      assert {resp.status, stored} == {400, [["zzz"]]},
             "PATCH {code: \"abcdef\"} answered #{resp.status} #{resp.body} and stored #{inspect(stored)}"
    end

    test "a number is not rounded into the domain's scale by a cast", %{base: base, db: db} do
      # An assignment rounds a numeric to the column's scale too, so 1.239 is
      # stored as 1.24 either way; what must not happen is an overflow being
      # accepted, or a value changed where an assignment would refuse it.
      resp = request!(:post, base <> "/goods", json: %{id: 3, price: 100_000})
      assert resp.status == 400, "got #{resp.status}: #{resp.body}"
      assert json(resp)["code"] == "22003"
      assert count(db, "goods", "id = 3") == 0
    end
  end

  describe "a modifier that is not written in parentheses" do
    # `interval hour` restricts the fields an interval keeps: an explicit cast
    # to it drops the minutes and seconds of the value being compared.
    test "an interval is compared as sent", %{base: base} do
      assert ids(base, "/goods", [{"took", "eq.02:03:04"}]) == []
      assert ids(base, "/goods", [{"took", "eq.02:00:00"}]) == [1]
      assert ids(base, "/goods", [{"took", "lt.02:00:01"}]) == [1]
    end

    test "a fractional second is not rounded away", %{base: base} do
      assert ids(base, "/goods", [{"span", "eq.1 day 00:00:01.4"}]) == []
      assert ids(base, "/goods", [{"span", "lt.1 day 00:00:01.4"}]) == [1]
      assert ids(base, "/goods", [{"at_s", "eq.2026-01-01T00:00:01.4Z"}]) == []
      assert ids(base, "/goods", [{"at_s", "lt.2026-01-01T00:00:01.4Z"}]) == [1]
    end

    test "\"char\", character(n)[] and numeric(p,s)[] compare as sent", %{base: base} do
      assert ids(base, "/goods", [{"flag", "eq.a"}]) == [1]
      assert ids(base, "/goods", [{"flag", "in.(a,b)"}]) == [1]
      assert ids(base, "/goods", [{"tri", "cs.{abc}"}]) == [1]
      assert ids(base, "/goods", [{"tri", "cs.{abcdef}"}]) == []
      assert ids(base, "/goods", [{"amounts", "cs.{1.234}"}]) == []
      assert ids(base, "/goods", [{"amounts", "eq.{1.23}"}]) == [1]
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
