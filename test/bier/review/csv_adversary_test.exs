defmodule Bier.Adversary.CsvTest do
  @moduledoc """
  Adversarial tests for `text/csv` request bodies (`lib/bier/csv.ex`, and
  `parse_csv/1` / `csv_rows/2` in `lib/bier/mutation.ex`), changed in
  4f22e51..a24779f (#180).

  PostgREST v16.6 reads a CSV body with cassava's `decodeByName`
  (`getPayload`, `ApiRequest/Payload.hs`):

      json <- csvToJson <$> first BS.pack (CSV.decodeByName reqBody)
      note "All lines must have same number of fields" $ payloadAttributes (JSON.encode json) json

  and cassava (`Data.Csv.Encoding.csvWithHeader`, `Data.Csv.Parser`,
  `Data.Csv.Types.toNamedRecord`) is where each record becomes a map:

      header !delim = V.fromList <$!> name delim `sepByDelim1'` delim <* endOfLine
      toNamedRecord hdr v = HM.fromList . V.toList $ V.zip hdr v

  `V.zip` stops at the shorter of the two, so a record LONGER than the header
  loses its extra fields and one SHORTER than the header loses the header's
  last names; the "same number of fields" message is only `payloadAttributes`
  finding two rows whose key SETS differ.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "adv_csv"

  setup_all do
    base = Bier.ConformanceServer.base_opts()

    conn_opts =
      base
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    db = start_supervised!({Postgrex, conn_opts})

    for sql <- [
          "DROP SCHEMA IF EXISTS #{@schema} CASCADE",
          "CREATE SCHEMA #{@schema}",
          "CREATE TABLE #{@schema}.people (id int PRIMARY KEY, name text, note text DEFAULT 'dflt')",
          "CREATE TABLE #{@schema}.words (w text)"
        ] do
      Postgrex.query!(db, sql, [])
    end

    port = TestPorts.free_port()

    opts =
      Keyword.merge(base,
        name: :"adv_csv_#{System.unique_integer([:positive])}",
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

    %{base: "http://127.0.0.1:#{port}", db: db}
  end

  setup %{db: db} do
    Postgrex.query!(db, "TRUNCATE #{@schema}.people, #{@schema}.words", [])
    Postgrex.query!(db, "INSERT INTO #{@schema}.people VALUES (1, 'one', 'n1')", [])
    :ok
  end

  defp csv!(method, base, path, body, prefer \\ "return=representation") do
    Req.request!(
      method: method,
      url: base <> path,
      body: body,
      headers: [{"content-type", "text/csv"}, {"prefer", prefer}],
      retry: false,
      decode_body: false
    )
  end

  defp json(resp), do: Bier.json_library().decode!(resp.body)

  defp status!(resp, status) do
    assert resp.status == status, "got #{resp.status}: #{resp.body}"
    resp
  end

  defp rows(db, sql) do
    Postgrex.query!(db, sql, []).rows
  end

  describe "Bier.Csv.parse/1" do
    test "quotes at the edges of the input" do
      assert Bier.Csv.parse(~s("")) == {:ok, []}
      assert Bier.Csv.parse(~s("""")) == {:ok, [[~s(")]]}
      assert Bier.Csv.parse(~s(a,"")) == {:ok, [["a", ""]]}
      assert Bier.Csv.parse(~s("",a)) == {:ok, [["", "a"]]}
      assert Bier.Csv.parse(~s("a""")) == {:ok, [[~s(a")]]}
      assert Bier.Csv.parse(~s("a"")) == {:error, :invalid_csv}
      assert Bier.Csv.parse(~s(")) == {:error, :invalid_csv}
    end

    test "CR, LF and CRLF inside quotes are data, outside they end a record" do
      assert Bier.Csv.parse("a,\"x\r\ny\"\r\nb,\"x\ry\"\rc,\"x\ny\"\n") ==
               {:ok, [["a", "x\r\ny"], ["b", "x\ry"], ["c", "x\ny"]]}
    end

    test "a record of only commas is a record of empty fields" do
      assert Bier.Csv.parse("a,b,c\n,,\n") == {:ok, [["a", "b", "c"], ["", "", ""]]}
    end

    test "a megabyte field, and a hundred thousand records, are read in one piece" do
      big = String.duplicate("x", 1_000_000)
      assert {:ok, [["a"], [^big]]} = Bier.Csv.parse("a\n" <> big)

      quoted = String.duplicate(~s(""), 200_000)
      assert {:ok, [["a"], [unescaped]]} = Bier.Csv.parse(~s(a\n") <> quoted <> ~s("))
      assert unescaped == String.duplicate(~s("), 200_000)

      many = String.duplicate("1,2\n", 100_000)
      assert {:ok, records} = Bier.Csv.parse("a,b\n" <> many)
      assert length(records) == 100_001
    end
  end

  describe "a CSV body the way cassava reads it" do
    test "a byte order mark is part of the first header name", %{base: base, db: db} do
      # cassava has no BOM handling: the first column is `﻿id`, which is
      # not a column of the table.
      resp = csv!(:post, base, "/people", <<0xEF, 0xBB, 0xBF, "id,name\n10,a\n">>)

      assert json(status!(resp, 400))["code"] == "PGRST204"
      assert rows(db, "SELECT count(*) FROM #{@schema}.people") == [[1]]
    end

    test "a lone CR ends a record, and is data inside quotes", %{base: base, db: db} do
      resp =
        csv!(
          :post,
          base,
          "/people",
          "id,name,note\r10,\"a\rb\",x\r11,\"c\r\nd\",y",
          "return=minimal"
        )

      status!(resp, 201)

      assert rows(db, "SELECT id, name FROM #{@schema}.people WHERE id >= 10 ORDER BY id") ==
               [[10, "a\rb"], [11, "c\r\nd"]]
    end

    test "a quoted header names its columns", %{base: base} do
      resp = csv!(:post, base, "/people?select=id,name", ~s("id","name"\n10,"a"\n))

      assert json(status!(resp, 201)) == [%{"id" => 10, "name" => "a"}]
    end

    test "a header name given twice keeps the last field", %{base: base} do
      # `HM.fromList` over the zipped pairs: a later pair replaces an earlier one.
      resp = csv!(:post, base, "/people?select=id,name", "id,name,name\n10,first,second\n")

      assert json(status!(resp, 201)) == [%{"id" => 10, "name" => "second"}]
    end

    test "a record of only commas is a row of empty strings", %{base: base, db: db} do
      # '' is not an integer: PostgreSQL's 22P02, with an envelope
      resp = csv!(:post, base, "/people", "id,name,note\n,,\n")
      assert json(status!(resp, 400))["code"] == "22P02"

      resp = csv!(:post, base, "/people?select=id,name,note", "id,name,note\n10,,\n")
      assert json(status!(resp, 201)) == [%{"id" => 10, "name" => "", "note" => ""}]
      assert rows(db, "SELECT count(*) FROM #{@schema}.people") == [[2]]
    end

    test "a megabyte field is stored whole", %{base: base, db: db} do
      big = String.duplicate("é", 500_000)
      resp = csv!(:post, base, "/people", "id,name\n10,\"" <> big <> "\"\n", "return=minimal")

      status!(resp, 201)
      assert rows(db, "SELECT length(name) FROM #{@schema}.people WHERE id = 10") == [[500_000]]
    end

    test "a single-column body skips blank lines, quoted or not", %{base: base, db: db} do
      # `blankLine v = V.length v == 1 && B.null (V.head v)`: a record of one
      # empty field, however that field was written.
      resp = csv!(:post, base, "/words", "w\na\n\n\"\"\nb\n", "return=minimal")

      status!(resp, 201)
      assert rows(db, "SELECT w FROM #{@schema}.words ORDER BY w") == [["a"], ["b"]]
    end

    test "bytes that are not UTF-8 are refused with an envelope, in a header too", %{
      base: base,
      db: db
    } do
      resp = csv!(:post, base, "/people", <<"id,name\n10,caf", 0xE9, "\n">>)
      assert resp.status == 400, "got #{resp.status}: #{resp.body}"
      assert %{"code" => _} = json(resp)

      resp = csv!(:post, base, "/people", <<"id,n", 0xFF, "me\n10,a\n">>)
      assert resp.status == 400, "got #{resp.status}: #{resp.body}"
      assert %{"code" => _} = json(resp)

      assert rows(db, "SELECT count(*) FROM #{@schema}.people") == [[1]]
    end

    test "a NUL byte in a field is PostgreSQL's error, with an envelope", %{base: base} do
      resp = csv!(:post, base, "/people", <<"id,name\n10,a", 0, "b\n">>)

      assert resp.status == 400, "got #{resp.status}: #{resp.body}"
      assert %{"code" => _} = json(resp)
    end

    test "PATCH takes its values from a CSV row", %{base: base, db: db} do
      resp =
        csv!(:patch, base, "/people?id=eq.1&select=name,note", ~s(name,note\n"new, name",NULL\n))

      assert json(status!(resp, 200)) == [%{"name" => "new, name", "note" => nil}]

      assert rows(db, "SELECT name, note FROM #{@schema}.people WHERE id = 1") == [
               ["new, name", nil]
             ]
    end
  end

  describe "a record whose width is not the header's" do
    # `toNamedRecord hdr v = HM.fromList . V.toList $ V.zip hdr v`
    test "longer than the header: the extra fields are dropped", %{base: base, db: db} do
      resp = csv!(:post, base, "/people?select=id,name", "id,name\n10,a,\n11,b,extra,more\n")

      assert json(status!(resp, 201)) == [
               %{"id" => 10, "name" => "a"},
               %{"id" => 11, "name" => "b"}
             ]

      assert rows(db, "SELECT count(*) FROM #{@schema}.people") == [[3]]
    end

    test "every record shorter by the same fields: those columns are not written", %{base: base} do
      # every row is the map {id, name}: the keys match, `note` is not among
      # the columns of the INSERT and takes its DEFAULT
      resp = csv!(:post, base, "/people?select=id,name,note", "id,name,note\n10,a\n11,b\n")

      assert json(status!(resp, 201)) == [
               %{"id" => 10, "name" => "a", "note" => "dflt"},
               %{"id" => 11, "name" => "b", "note" => "dflt"}
             ]
    end

    test "records of different widths are refused", %{base: base, db: db} do
      resp = csv!(:post, base, "/people", "id,name,note\n10,a,x\n11,b\n")

      assert json(status!(resp, 400))["message"] == "All lines must have same number of fields"
      assert rows(db, "SELECT count(*) FROM #{@schema}.people") == [[1]]
    end
  end

  describe "a header" do
    test "with no line end after it is not a CSV document", %{base: base} do
      # `header !delim = … <* endOfLine`, and
      # `endOfLine = (A.word8 newline $> ()) <|> (string "\r\n" $> ()) <|> (A.word8 cr $> ())`:
      # the header must be terminated; `decodeByName` fails and the request is
      # a 400 PGRST102.
      resp = csv!(:post, base, "/people", "id,name")

      assert json(status!(resp, 400))["code"] == "PGRST102"
    end
  end

  describe "?columns= with a CSV body" do
    test "does not narrow the columns of the header", %{base: base} do
      # `getPayload`: `cols = case (checkedPayload, columns) of
      #   (Just ProcessedJSON{payKeys}, _) -> payKeys` — a CSV body is a
      # `ProcessedJSON`, whose own keys are the columns; `?columns=` is read
      # only beside a `RawJSON` (a JSON body).
      resp = csv!(:post, base, "/people?columns=id&select=id,name", "id,name\n10,a\n")

      assert json(status!(resp, 201)) == [%{"id" => 10, "name" => "a"}]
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
