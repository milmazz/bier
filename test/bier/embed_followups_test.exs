defmodule Bier.EmbedFollowupsTest do
  @moduledoc """
  Resource embedding, where no conformance case pins the behaviour (#179).

  Each group names what upstream does and where: `findRel` and
  `addNullEmbedFilters` and `treeRestrictRange` in `Plan.hs`, `compressedRel`
  and `relHint` in `Error.hs`, `readPlanToCountQuery` in `QueryBuilder.hs`
  (PostgREST v16.6).
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "embed_fu"
  @private "embed_fu_private"

  setup_all do
    base = Bier.ConformanceServer.base_opts()

    conn_opts =
      base
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    {:ok, db} = Postgrex.start_link(conn_opts)

    for sql <- [
          "DROP SCHEMA IF EXISTS #{@schema} CASCADE",
          "DROP SCHEMA IF EXISTS #{@private} CASCADE",
          "CREATE SCHEMA #{@private}",
          "CREATE SCHEMA #{@schema}",

          # A foreign key whose target is not exposed.
          "CREATE TABLE #{@private}.accounts (id int PRIMARY KEY, name text)",
          "INSERT INTO #{@private}.accounts VALUES (1, 'hidden')",
          """
          CREATE TABLE #{@schema}.profiles (
            id int PRIMARY KEY,
            account_id int REFERENCES #{@private}.accounts(id),
            bio text
          )
          """,
          "INSERT INTO #{@schema}.profiles VALUES (1, 1, 'hello')",

          # A foreign key whose constraint carries the name of its own table.
          "CREATE TABLE #{@schema}.country (id int PRIMARY KEY, name text)",
          """
          CREATE TABLE #{@schema}.capital (
            id int PRIMARY KEY,
            name text,
            country_id int,
            CONSTRAINT capital FOREIGN KEY (country_id) REFERENCES #{@schema}.country(id)
          )
          """,
          "INSERT INTO #{@schema}.country VALUES (1, 'Belgium'), (2, 'Peru')",
          "INSERT INTO #{@schema}.capital VALUES (1, 'Brussels', 1), (2, 'Lima', 2)",

          # Two tables referencing the same column of a third.
          "CREATE TABLE #{@schema}.users (id int PRIMARY KEY, name text)",
          """
          CREATE TABLE #{@schema}.orders (
            id int PRIMARY KEY,
            user_id int REFERENCES #{@schema}.users(id),
            note text
          )
          """,
          "CREATE TABLE #{@schema}.posts (id int PRIMARY KEY, user_id int REFERENCES #{@schema}.users(id))",
          "INSERT INTO #{@schema}.users VALUES (1, 'ana'), (2, 'bo'), (3, 'cy')",
          """
          INSERT INTO #{@schema}.orders VALUES
            (1, 1, 'a'), (2, 1, 'b'), (3, 1, 'c'), (4, 1, 'd'), (5, 1, 'e'), (6, 2, 'f')
          """,
          "INSERT INTO #{@schema}.posts VALUES (1, 1)",
          """
          CREATE FUNCTION #{@schema}.all_users() RETURNS SETOF #{@schema}.users
          LANGUAGE sql STABLE AS $$ SELECT * FROM #{@schema}.users ORDER BY id $$
          """,

          # A root relation whose name is the alias its own embed would take.
          "CREATE TABLE #{@schema}.items (id int PRIMARY KEY, name text)",
          """
          CREATE TABLE #{@schema}.items_1 (
            id int PRIMARY KEY,
            item_id int REFERENCES #{@schema}.items(id),
            label text
          )
          """,
          "INSERT INTO #{@schema}.items VALUES (1, 'widget'), (2, 'gadget')",
          "INSERT INTO #{@schema}.items_1 VALUES (10, 1, 'first'), (11, 2, 'second')",

          # An output alias that is also the name of another column.
          "CREATE TABLE #{@schema}.people (id int PRIMARY KEY, name text, full_name text)",
          "INSERT INTO #{@schema}.people VALUES (1, 'b', 'Zed'), (2, 'a', 'Yan'), (3, 'c', 'Abe')",
          "CREATE TABLE #{@schema}.people_written (LIKE #{@schema}.people INCLUDING ALL)",
          """
          CREATE FUNCTION #{@schema}.all_people() RETURNS SETOF #{@schema}.people
          LANGUAGE sql STABLE AS $$ SELECT * FROM #{@schema}.people $$
          """,

          # Self-references: a plain one, and one that is also UNIQUE.
          """
          CREATE TABLE #{@schema}.tree (
            id int PRIMARY KEY,
            name text,
            parent_id int REFERENCES #{@schema}.tree(id)
          )
          """,
          "INSERT INTO #{@schema}.tree VALUES (1, 'root', NULL), (2, 'kid1', 1), (3, 'kid2', 1)",
          """
          CREATE TABLE #{@schema}.chain (
            id int PRIMARY KEY,
            name text,
            next_id int UNIQUE REFERENCES #{@schema}.chain(id)
          )
          """,
          "INSERT INTO #{@schema}.chain VALUES (3, 'c', NULL), (2, 'b', 3), (1, 'a', 2)",
          "CREATE TABLE #{@schema}.places (id int PRIMARY KEY, spot geometry(Point, 4326))",
          "INSERT INTO #{@schema}.places VALUES (1, 'SRID=4326;POINT(1 2)'), (2, 'SRID=4326;POINT(3 4)')"
        ] do
      Postgrex.query!(db, sql, [])
    end

    {pid, base_url} = start_instance(base, [])
    {capped_pid, capped_url} = start_instance(base, db_max_rows: 2)

    on_exit(fn ->
      for instance <- [pid, capped_pid], Process.alive?(instance), do: stop_instance(instance)
      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@private} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{base: base_url, capped: capped_url}
  end

  defp start_instance(base, overrides) do
    port = TestPorts.free_port()

    opts =
      base
      |> Keyword.merge(
        name: :"embed_fu_#{System.unique_integer([:positive])}",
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

  defp get!(base, path, headers \\ []) do
    Req.request!(
      method: :get,
      url: base <> path,
      headers: headers,
      retry: false,
      decode_body: false
    )
  end

  defp json(resp), do: Bier.json_library().decode!(resp.body)

  defp ok!(resp) do
    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    json(resp)
  end

  defp error!(resp, status) do
    assert resp.status == status, "got #{resp.status}: #{resp.body}"
    json(resp)
  end

  describe "a foreign key whose target is not exposed" do
    # `findRel` looks relationships up under `(origin, schema)`, the schema being
    # the FOREIGN table's: one that leaves the schema is not found.
    test "is not a relationship: 400 PGRST200, by table name", %{base: base} do
      body = error!(get!(base, "/profiles?select=*,accounts(*)"), 400)

      assert body["code"] == "PGRST200"

      assert body["message"] ==
               "Could not find a relationship between 'profiles' and 'accounts' in the schema cache"
    end

    test "nor by the referencing column or the constraint", %{base: base} do
      for target <- ["account_id", "profiles_account_id_fkey"] do
        body = error!(get!(base, "/profiles?select=*,#{target}(*)"), 400)

        assert body["code"] == "PGRST200"
        # The hint suggests relations of this schema, never the hidden table.
        refute to_string(body["hint"]) =~ "accounts"
      end
    end

    test "and the relation itself still reads, as does the root document", %{base: base} do
      assert [%{"id" => 1, "account_id" => 1}] = ok!(get!(base, "/profiles"))
      assert %{"paths" => %{"/profiles" => _}} = ok!(get!(base, "/"))
    end
  end

  describe "a relationship reachable by two spellings of one target" do
    test "is one relationship, not two", %{base: base} do
      # The constraint is named `capital`, like its table: the table name and the
      # constraint name select the same foreign key.
      assert ok!(get!(base, "/country?select=name,capital(name)&order=id")) == [
               %{"name" => "Belgium", "capital" => [%{"name" => "Brussels"}]},
               %{"name" => "Peru", "capital" => [%{"name" => "Lima"}]}
             ]
    end
  end

  describe "an ambiguous embed named by something other than the table" do
    test "describes each relationship by its own table, and its hints can be followed",
         %{base: base} do
      # `orders.user_id` and `posts.user_id` both reference `users.id`.
      body = error!(get!(base, "/users?select=id(*)"), 300)

      assert body["code"] == "PGRST201"

      assert body["message"] ==
               "Could not embed because more than one relationship was found for 'users' and 'id'"

      # `compressedRel`: `qiName relTable <> " with " <> qiName relForeignTable`.
      assert Enum.sort(Enum.map(body["details"], & &1["embedding"])) ==
               ["users with orders", "users with posts"]

      # `relHint`: `'<relForeignTable>!<constraint>'`.
      assert body["hint"] ==
               "Try changing 'id' to one of the following: 'orders!orders_user_id_fkey', " <>
                 "'posts!posts_user_id_fkey'. Find the desired relationship in the 'details' key."

      for hinted <- ["orders!orders_user_id_fkey", "posts!posts_user_id_fkey"] do
        assert [%{"id" => 1} | _] = ok!(get!(base, "/users?select=id,#{hinted}(id)&order=id"))
      end
    end
  end

  describe "db-max-rows" do
    # `treeRestrictRange`: `nodeRestrictRange maxRows <$> request` — every node
    # of the read tree, not just its root.
    test "bounds an embedded resource too", %{capped: capped} do
      assert ok!(get!(capped, "/users?select=id,orders(id)&order=id&orders.order=id")) == [
               %{"id" => 1, "orders" => [%{"id" => 1}, %{"id" => 2}]},
               %{"id" => 2, "orders" => [%{"id" => 6}]}
             ]
    end

    test "is the upper bound of an embed's own limit", %{capped: capped} do
      path = "/users?select=id,orders(id)&id=eq.1&orders.order=id"

      assert [%{"orders" => [%{"id" => 1}]}] = ok!(get!(capped, path <> "&orders.limit=1"))

      assert [%{"orders" => [%{"id" => 1}, %{"id" => 2}]}] =
               ok!(get!(capped, path <> "&orders.limit=4"))

      # ...and an offset still moves the window it bounds.
      assert [%{"orders" => [%{"id" => 3}, %{"id" => 4}]}] =
               ok!(get!(capped, path <> "&orders.offset=2"))
    end

    test "bounds the embeds of a function's result", %{capped: capped} do
      assert [%{"id" => 1, "orders" => [_, _]}, %{"id" => 2}] =
               ok!(get!(capped, "/rpc/all_users?select=id,orders(id)"))
    end

    test "leaves a to-one embed alone", %{capped: capped} do
      assert [%{"id" => 1, "users" => %{"name" => "ana"}}, _] =
               ok!(get!(capped, "/orders?select=id,users(name)&order=id"))
    end

    test "does not bound the representation a write returns", %{capped: capped} do
      # `treeRestrictRange _ (ActDb (ActRelationMut _ _)) request = Right request`
      resp =
        Req.request!(
          method: :patch,
          url: capped <> "/users?id=eq.1&select=id,orders(id)",
          json: %{name: "ana"},
          headers: [{"prefer", "return=representation"}],
          retry: false,
          decode_body: false
        )

      assert [%{"id" => 1, "orders" => orders}] = ok!(resp)
      assert length(orders) == 5
    end

    test "is not applied where it is not configured", %{base: base} do
      assert [%{"orders" => orders}] = ok!(get!(base, "/users?select=orders(id)&id=eq.1"))
      assert length(orders) == 5
    end
  end

  describe "a filter on the name of an embedded resource" do
    # `addNullEmbedFilters`: only `OpExpr b (Is IsNull)` becomes a null test on
    # the embed; `_ -> Right flt` leaves every other operator a column filter.
    test "is a null test for is.null and not.is.null", %{base: base} do
      assert ok!(get!(base, "/users?select=name,orders()&orders=is.null")) ==
               [%{"name" => "cy"}]

      assert ok!(get!(base, "/users?select=name,orders()&orders=not.is.null&order=id")) ==
               [%{"name" => "ana"}, %{"name" => "bo"}]
    end

    test "is a filter on the column, when the embed is named by a column", %{base: base} do
      # `user_id` is the embed (by its foreign key column) AND the column.
      assert ok!(get!(base, "/orders?select=id,user_id(name)&user_id=eq.2")) ==
               [%{"id" => 6, "user_id" => %{"name" => "bo"}}]

      assert [_, _, _, _, _] =
               ok!(get!(base, "/orders?select=id,user_id(name)&user_id=in.(1)"))

      assert ok!(get!(base, "/orders?select=id,user_id(name)&user_id=gt.1")) ==
               [%{"id" => 6, "user_id" => %{"name" => "bo"}}]
    end

    test "is a filter on a column the relation does not have, otherwise", %{base: base} do
      for filter <- ["orders=eq.5", "orders=is.not_null", "orders=is.true", "orders=like.*a*"] do
        body = error!(get!(base, "/users?select=name,orders()&#{filter}"), 400)

        assert body["code"] == "42703", "#{filter}: #{inspect(body)}"
        assert body["message"] == "column users.orders does not exist"
      end
    end

    test "is told apart inside or=()", %{base: base} do
      assert ok!(get!(base, "/users?select=name,orders()&or=(orders.is.null,id.eq.1)&order=id")) ==
               [%{"name" => "ana"}, %{"name" => "cy"}]

      body = error!(get!(base, "/users?select=name,orders()&or=(orders.eq.5,id.eq.1)"), 400)
      assert body["code"] == "42703"
    end
  end

  describe "an embed named by its alias and by its relation name in one request" do
    test "applies the filters given under both names", %{base: base} do
      path =
        "/users?select=id,the_orders:orders(id,note)&id=eq.1" <>
          "&orders.id=gt.2&the_orders.note=in.(b,c)"

      # id > 2 alone is [3, 4, 5]; note in (b, c) alone is [2, 3].
      assert ok!(get!(base, path)) == [
               %{"id" => 1, "the_orders" => [%{"id" => 3, "note" => "c"}]}
             ]
    end

    test "takes the limit given under the alias", %{base: base} do
      path =
        "/users?select=id,an_orders:orders(id)&id=eq.1" <>
          "&an_orders.order=id&an_orders.limit=2&orders.limit=1"

      assert ok!(get!(base, path)) == [
               %{"id" => 1, "an_orders" => [%{"id" => 1}, %{"id" => 2}]}
             ]
    end

    # No request is sent: the rule is in `resolve_target_names/2`, which needs
    # only the parsed plan. Neither path is the canonical `a.b`.
    test "two spellings that are each half legacy: the one canonical at the outer level wins" do
      {:ok, plan} =
        Bier.QueryParser.parse_request(
          "select=id,a:orders(id,b:items(id))&a.items.limit=2&orders.b.limit=1"
        )

      {:ok, plan} = Bier.Embed.resolve_target_names(plan)
      assert plan.embed_limits == %{["a", "b"] => 2}
    end
  end

  describe "a root relation named like the alias of its own embed" do
    test "still joins to the embedded relation", %{base: base} do
      # The embed of `items` at depth 1 is aliased `items_1`: the root's name.
      assert ok!(get!(base, "/items_1?select=label,items(name)&order=id")) == [
               %{"label" => "first", "items" => %{"name" => "widget"}},
               %{"label" => "second", "items" => %{"name" => "gadget"}}
             ]
    end

    test "under !inner and under a null test too", %{base: base} do
      assert [%{"label" => "first"}] =
               ok!(get!(base, "/items_1?select=label,items!inner(name)&items.name=eq.widget"))

      assert ok!(get!(base, "/items_1?select=label,items()&items=is.null")) == []
    end

    test "and from the other side", %{base: base} do
      assert ok!(get!(base, "/items?select=name,items_1(label)&order=id")) == [
               %{"name" => "widget", "items_1" => [%{"label" => "first"}]},
               %{"name" => "gadget", "items_1" => [%{"label" => "second"}]}
             ]
    end
  end

  describe "the exact count of a page with no rows" do
    # `readPlanToCountQuery` counts what the read returns: an `!inner` embed is
    # an `EXISTS`, a null test on an embed a `[NOT] EXISTS`.
    @count [{"prefer", "count=exact"}]

    defp total(resp) do
      assert resp.status in [200, 206], "got #{resp.status}: #{resp.body}"
      assert [range] = resp.headers["content-range"]
      range |> String.split("/") |> List.last()
    end

    test "applies an !inner embed", %{base: base} do
      path = "/users?select=id,orders!inner(id)"

      # Three users, two of them with orders.
      assert total(get!(base, path, @count)) == "2"
      assert total(get!(base, path <> "&limit=0", @count)) == "2"
    end

    test "applies an !inner embed's own filters", %{base: base} do
      path = "/users?select=id,orders!inner(id)&orders.id=eq.6"

      assert total(get!(base, path, @count)) == "1"
      assert total(get!(base, path <> "&limit=0", @count)) == "1"
    end

    test "applies a null test on an embed", %{base: base} do
      assert total(get!(base, "/users?select=id,orders()&orders=is.null&limit=0", @count)) == "1"

      assert total(get!(base, "/users?select=id,orders()&orders=not.is.null&limit=0", @count)) ==
               "2"
    end

    test "applies a null test nested in or=()", %{base: base} do
      path = "/users?select=id,orders()&or=(orders.is.null,id.eq.1)"

      assert total(get!(base, path, @count)) == "2"
      assert total(get!(base, path <> "&limit=0", @count)) == "2"
    end

    test "is planned over the same query", %{base: base} do
      resp =
        get!(base, "/users?select=id,orders()&or=(orders.is.null,id.eq.1)", [
          {"prefer", "count=planned"}
        ])

      assert resp.status in [200, 206], "got #{resp.status}: #{resp.body}"
    end

    test "is taken for a GeoJSON page", %{base: base} do
      geojson = [{"accept", "application/geo+json"} | @count]

      assert total(get!(base, "/places", geojson)) == "2"

      resp = get!(base, "/places?limit=0", geojson)
      assert total(resp) == "2"
      assert json(resp) == %{"type" => "FeatureCollection", "features" => []}
    end

    test "is taken when the count is estimated and the estimate is not used", %{base: base} do
      estimated = [{"prefer", "count=estimated"}]

      assert total(get!(base, "/users?limit=0", estimated)) == "3"
      assert total(get!(base, "/users?id=gt.1&limit=0", estimated)) == "2"
      assert total(get!(base, "/users?select=id,orders!inner(id)&limit=0", estimated)) == "2"
    end

    # `total/1` refuses a 416, so this one reads the response itself.
    test "an offset past the end of a GeoJSON read names the real total", %{base: base} do
      resp = get!(base, "/places?offset=5", [{"accept", "application/geo+json"} | @count])

      assert resp.status == 416, "got #{resp.status}: #{resp.body}"
      assert resp.headers["content-range"] == ["*/2"]
      assert json(resp)["details"] == "An offset of 5 was requested, but there are only 2 rows."
    end
  end

  describe "ordering by a column whose name is also an output alias" do
    # upstream qualifies every order term with the relation.
    test "orders by the column", %{base: base} do
      assert ok!(get!(base, "/people?select=name:full_name&order=name")) ==
               [%{"name" => "Yan"}, %{"name" => "Zed"}, %{"name" => "Abe"}]

      assert ok!(get!(base, "/people?select=name:full_name&order=name.desc")) ==
               [%{"name" => "Abe"}, %{"name" => "Zed"}, %{"name" => "Yan"}]
    end

    test "on a function's result too", %{base: base} do
      assert ok!(get!(base, "/rpc/all_people?select=name:full_name&order=name")) ==
               [%{"name" => "Yan"}, %{"name" => "Zed"}, %{"name" => "Abe"}]
    end

    test "in the representation a write returns", %{base: base} do
      resp =
        Req.request!(
          method: :post,
          url: base <> "/people_written?select=name:full_name&order=name",
          json: [
            %{id: 1, name: "b", full_name: "Zed"},
            %{id: 2, name: "a", full_name: "Yan"},
            %{id: 3, name: "c", full_name: "Abe"}
          ],
          headers: [{"prefer", "return=representation"}],
          retry: false,
          decode_body: false
        )

      assert resp.status == 201, "got #{resp.status}: #{resp.body}"
      assert json(resp) == [%{"name" => "Yan"}, %{"name" => "Zed"}, %{"name" => "Abe"}]
    end
  end

  describe "a self-referencing foreign key" do
    # `findRel`'s `relIsSelf` branch: the table name is the one-to-many side,
    # the referencing column the many-to-one side; a hint must be that column,
    # on the table name.
    test "embeds the rows pointing at me by the table name", %{base: base} do
      assert ok!(get!(base, "/tree?select=name,tree(name)&id=eq.1&tree.order=id")) ==
               [%{"name" => "root", "tree" => [%{"name" => "kid1"}, %{"name" => "kid2"}]}]
    end

    test "embeds the row I point at by the column", %{base: base} do
      assert ok!(get!(base, "/tree?select=name,parent_id(name)&id=eq.2")) ==
               [%{"name" => "kid1", "parent_id" => %{"name" => "root"}}]
    end

    test "takes the referencing column as its only hint", %{base: base} do
      assert ok!(get!(base, "/tree?select=name,kids:tree!parent_id(name)&id=eq.1&kids.order=id")) ==
               [%{"name" => "root", "kids" => [%{"name" => "kid1"}, %{"name" => "kid2"}]}]

      for embed <- [
            # the referenced column, and the constraint, are not hints here
            "tree!id(name)",
            "tree!tree_parent_id_fkey(name)",
            # a hint requires the table name as the target
            "parent_id!parent_id(name)",
            # and the constraint is not a target
            "tree_parent_id_fkey(name)"
          ] do
        body = error!(get!(base, "/tree?select=name,#{embed}"), 400)
        assert body["code"] == "PGRST200", "#{embed}: #{inspect(body)}"
      end
    end

    test "that is also UNIQUE resolves by the same rules, to one row each way", %{base: base} do
      # Upstream leaves one-to-one self-relationships a TODO; Bier applies the
      # two rules above, and both sides are to-one.
      assert ok!(get!(base, "/chain?select=name,chain(name)&id=eq.2")) ==
               [%{"name" => "b", "chain" => %{"name" => "a"}}]

      assert ok!(get!(base, "/chain?select=name,next_id(name)&id=eq.2")) ==
               [%{"name" => "b", "next_id" => %{"name" => "c"}}]

      assert ok!(get!(base, "/chain?select=name,prev:chain!next_id(name)&id=eq.2")) ==
               [%{"name" => "b", "prev" => %{"name" => "a"}}]

      # The ends of the chain have nothing on one side.
      assert ok!(get!(base, "/chain?select=name,chain(name),next_id(name)&id=in.(1,3)&order=id")) ==
               [
                 %{"name" => "a", "chain" => nil, "next_id" => %{"name" => "b"}},
                 %{"name" => "c", "chain" => %{"name" => "b"}, "next_id" => nil}
               ]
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
