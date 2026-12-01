defmodule Bier.ReviewFindingsTest do
  @moduledoc """
  What the correctness review of the #175–#185 follow-ups found: inputs the
  first round of fixes did not reach. Each group names the issue it belongs to
  and the upstream rule (PostgREST v16.6) it was checked against.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "rev_fu"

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
          "CREATE DOMAIN #{@schema}.code3 AS varchar(3)",
          "CREATE DOMAIN #{@schema}.doc AS jsonb",
          "CREATE TABLE #{@schema}.codes (id int PRIMARY KEY, code #{@schema}.code3, extra #{@schema}.doc)",
          "CREATE TABLE #{@schema}.items (id int PRIMARY KEY, name text, qty int)",
          "CREATE TABLE #{@schema}.tags (id int PRIMARY KEY, item_id int REFERENCES #{@schema}.items(id))",
          "CREATE TABLE #{@schema}.users (id int PRIMARY KEY, name text)",
          "CREATE TABLE #{@schema}.orders (id int PRIMARY KEY, user_id int REFERENCES #{@schema}.users(id))",
          "CREATE TABLE #{@schema}.posts (id int PRIMARY KEY, user_id int REFERENCES #{@schema}.users(id))",
          "INSERT INTO #{@schema}.users VALUES (1, 'has orders'), (2, 'has posts')",
          "INSERT INTO #{@schema}.orders VALUES (1, 1)",
          "INSERT INTO #{@schema}.posts VALUES (1, 2)",
          """
          CREATE FUNCTION #{@schema}.by_country(code char(3)) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT code::text $$
          """,
          """
          CREATE FUNCTION #{@schema}.joined(codes char(2)[]) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT array_to_string(codes, ',') $$
          """,
          """
          CREATE FUNCTION #{@schema}.bits(b bit(3)) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT b::text $$
          """,
          "CREATE FUNCTION #{@schema}.which(a int) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'one' $$",
          """
          CREATE FUNCTION #{@schema}.which(a int, b int DEFAULT 1) RETURNS text LANGUAGE sql IMMUTABLE AS
          $$ SELECT 'two' $$
          """
        ] do
      Postgrex.query!(db, sql, [])
    end

    {pid, base_url} = start_instance(base, [])
    {capped_pid, capped_url} = start_instance(base, db_max_rows: 1)
    # The conformance fixtures' own schema, for its custom media handlers.
    {media_pid, media_url} = start_instance(base, db_schemas: ["test"], db_tx_end: :rollback)

    on_exit(fn ->
      for instance <- [pid, capped_pid, media_pid], Process.alive?(instance) do
        stop_instance(instance)
      end

      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{base: base_url, capped: capped_url, media: media_url, db: db}
  end

  setup %{db: db} do
    for sql <- [
          "TRUNCATE #{@schema}.tags, #{@schema}.items, #{@schema}.codes CASCADE",
          "INSERT INTO #{@schema}.items VALUES (1, 'one', 1), (2, 'two', 2), (3, 'three', 3)",
          "INSERT INTO #{@schema}.tags VALUES (1, 1), (2, 1)",
          "INSERT INTO #{@schema}.codes VALUES (1, 'abc', NULL), (2, 'xyz', NULL)"
        ] do
      Postgrex.query!(db, sql, [])
    end

    :ok
  end

  defp start_instance(base, overrides) do
    port = TestPorts.free_port()

    opts =
      base
      |> Keyword.merge(
        name: :"rev_fu_#{System.unique_integer([:positive])}",
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: [@schema],
        db_tx_end: :commit
      )
      |> Keyword.merge(overrides)

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)
    {pid, "http://127.0.0.1:#{port}"}
  end

  defp request!(method, url, opts) do
    [method: method, url: url, retry: false, decode_body: false]
    |> Keyword.merge(opts)
    |> Req.request!()
  end

  defp get!(base, path, headers \\ []), do: request!(:get, base <> path, headers: headers)

  defp write!(method, base, path, body, headers \\ []),
    do: request!(method, base <> path, json: body, headers: headers)

  defp json(resp), do: Bier.json_library().decode!(resp.body)

  defp status!(resp, status) do
    assert resp.status == status, "got #{resp.status}: #{resp.body}"
    resp
  end

  defp count(db, table, where \\ "true") do
    %{rows: [[n]]} =
      Postgrex.query!(db, "SELECT count(*) FROM #{@schema}.#{table} WHERE #{where}", [])

    n
  end

  @representation {"prefer", "return=representation"}
  @object {"accept", "application/vnd.pgrst.object+json"}

  describe "the representation a write returns (#180)" do
    # `addRanges`: `ActDb (ActRelationMut _ _) -> Right rReq`, and
    # `treeRestrictRange _ (ActDb (ActRelationMut _ _)) request = Right request`:
    # the read half of a mutation carries no range at all.
    test "is every row written, whatever db-max-rows is", %{capped: capped} do
      resp = write!(:patch, capped, "/items?id=gt.0&order=id", %{qty: 9}, [@representation])

      assert Enum.map(json(status!(resp, 200)), & &1["id"]) == [1, 2, 3]

      resp =
        write!(:post, capped, "/items?select=id&order=id", [%{id: 7}, %{id: 8}], [@representation])

      assert json(status!(resp, 201)) == [%{"id" => 7}, %{"id" => 8}]

      resp = write!(:delete, capped, "/items?id=gt.6&select=id&order=id", nil, [@representation])
      assert json(status!(resp, 200)) == [%{"id" => 7}, %{"id" => 8}]
    end

    test "is not cut by an embed's limit either", %{base: base} do
      resp =
        write!(
          :patch,
          base,
          "/items?id=eq.1&select=id,tags(id)&tags.limit=1&tags.order=id",
          %{qty: 9},
          [@representation]
        )

      assert json(status!(resp, 200)) == [%{"id" => 1, "tags" => [%{"id" => 1}, %{"id" => 2}]}]
    end

    test "a singular response is judged on the rows written, not on a cut body",
         %{capped: capped, db: db} do
      # `failNotSingular` uses `rsQueryTotal`. Under `db-max-rows: 1` the body
      # held one row of the three written, and the write committed with a 200.
      resp = write!(:patch, capped, "/items?id=gt.0", %{qty: 9}, [@representation, @object])

      assert json(status!(resp, 406))["code"] == "PGRST116"
      assert count(db, "items", "qty = 9") == 0

      resp = write!(:patch, capped, "/items?id=eq.2", %{qty: 9}, [@representation, @object])
      assert %{"id" => 2, "qty" => 9} = json(status!(resp, 200))
    end
  end

  describe "a column whose type is a domain over a type with a modifier (#177)" do
    # An explicit cast to the domain applies its base type's modifier without a
    # word, exactly as a cast to `varchar(3)` does.
    test "is compared with the value as sent", %{base: base, db: db} do
      assert json(status!(get!(base, "/codes?select=id&code=eq.abcdef"), 200)) == []
      assert json(status!(get!(base, "/codes?select=id&code=eq.abc"), 200)) == [%{"id" => 1}]

      assert json(status!(get!(base, "/codes?select=id&code=in.(abcdef,xyz)"), 200)) == [
               %{"id" => 2}
             ]

      status!(write!(:delete, base, "/codes?code=eq.abcdef", nil), 204)
      assert count(db, "codes") == 2
    end

    test "refuses a value that does not fit, on a write", %{base: base, db: db} do
      resp = write!(:post, base, "/codes", %{id: 3, code: "abcdef"})

      assert json(status!(resp, 400))["code"] == "22001"
      assert count(db, "codes") == 2

      status!(write!(:post, base, "/codes", %{id: 3, code: "ab"}), 201)
      resp = write!(:patch, base, "/codes?id=eq.3", %{code: "toolong"})
      assert json(status!(resp, 400))["code"] == "22001"
      assert count(db, "codes", "code = 'ab'") == 1
    end

    test "keeps the JSON structure of a value written to a domain over jsonb", %{base: base} do
      resp =
        write!(:post, base, "/codes?select=extra", %{id: 4, extra: %{"a" => [1, "two"]}}, [
          @representation
        ])

      assert json(status!(resp, 201)) == [%{"extra" => %{"a" => [1, "two"]}}]

      resp =
        write!(:post, base, "/codes?select=extra", %{id: 5, extra: "a string"}, [@representation])

      assert json(status!(resp, 201)) == [%{"extra" => "a string"}]
    end
  end

  describe "an RPC parameter of type character or bit (#176)" do
    # `funcsSqlQuery` maps both to their varying forms: "convert types that
    # ignore the length and accept any value till maximum size". `format_type`
    # gives the bare name, which means a length of one.
    test "receives the whole value", %{base: base} do
      assert json(status!(get!(base, "/rpc/by_country?code=USA"), 200)) == "USA"
      assert json(status!(write!(:post, base, "/rpc/by_country", %{code: "USA"}), 200)) == "USA"
      assert json(status!(get!(base, "/rpc/bits?b=101"), 200)) == "101"
    end

    test "as an array too", %{base: base} do
      resp = write!(:post, base, "/rpc/joined", %{codes: ["US", "DE"]})

      assert json(status!(resp, 200)) == "US,DE"
    end
  end

  describe "a payload that is an array of non-objects (#178)" do
    # `json_to_recordset` refuses it whether or not `?columns=` is given.
    test "is refused with ?columns= as well", %{base: base, db: db} do
      status!(write!(:post, base, "/items?columns=qty", [1, 2]), 400)
      assert count(db, "items") == 3

      status!(write!(:patch, base, "/items?id=eq.1&columns=qty", [5]), 400)
      assert count(db, "items", "id = 1 AND qty = 1") == 1
    end

    test "an array of objects with ?columns= is still taken", %{base: base, db: db} do
      status!(write!(:post, base, "/items?columns=id,qty", [%{id: 8, qty: 8, junk: 1}]), 201)
      assert count(db, "items", "id = 8 AND qty = 8") == 1
    end
  end

  describe "overloads and an argument none of them has (#176)" do
    # `matchesParams` compares the whole set of keys: no overload matches.
    test "is a routine that does not exist, not a choice between them", %{base: base} do
      resp = write!(:post, base, "/rpc/which", %{a: 1, zzz: 2})
      assert json(status!(resp, 404))["code"] == "PGRST202"

      assert json(status!(get!(base, "/rpc/which?a=1&zzz=2"), 404))["code"] == "PGRST202"

      # The ambiguity itself is unchanged.
      assert json(status!(get!(base, "/rpc/which?a=1"), 300))["code"] == "PGRST203"
    end
  end

  describe "max-affected on a call a custom media handler renders (#175)" do
    @geo2 {"accept", "application/vnd.geo2+json"}

    # `failExceedsMaxAffectedPref` runs for every `CallReadPlan`, whatever
    # renders it. `get_lines` returns two rows.
    test "is enforced, as it is echoed", %{media: media} do
      resp = get!(media, "/rpc/get_lines", [@geo2, {"prefer", "handling=strict, max-affected=1"}])

      assert json(status!(resp, 400))["code"] == "PGRST124"

      resp = get!(media, "/rpc/get_lines", [@geo2, {"prefer", "handling=strict, max-affected=5"}])

      status!(resp, 200)
      assert resp.headers["content-type"] == ["application/vnd.geo2+json"]
      assert resp.headers["preference-applied"] == ["handling=strict, max-affected=5"]
    end
  end

  describe "a null test on an embed, with another embed's alias in the way (#179)" do
    # `find (\\ReadPlan{relName, relAlias} -> fld == fromMaybe relName relAlias)`:
    # an embed answers to its alias when it has one.
    test "tests the embed that carries the name", %{base: base} do
      # `orders` is the alias of the posts embed; the orders embed is `a`.
      path = "/users?select=name,a:orders(id),orders:posts(id)&orders=is.null"

      assert [%{"name" => "has orders"}] = json(status!(get!(base, path), 200))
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
