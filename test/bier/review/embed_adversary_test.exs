defmodule Bier.Adversary.EmbedTest do
  @moduledoc """
  Adversarial tests for resource embedding changed in 4f22e51..a24779f (#179):
  `db-max-rows` on embedded resources, null tests on embeds, the count query,
  alias clashes between a root relation and its embeds, foreign keys leaving
  the exposed schemas, self-references, and ORDER BY qualification.

  Expected values are PostgREST v16.6's: `treeRestrictRange`,
  `addNullEmbedFilters`, `addOrders`, `findRel` (`Plan.hs`),
  `readPlanToCountQuery` and `getJoin` (`Query/QueryBuilder.hs`), `mainCall`
  (`Query/Statements.hs`).
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "adv_emb"
  @private "adv_emb_priv"

  setup_all do
    base = Bier.ConformanceServer.base_opts()

    conn_opts =
      base
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    db = start_supervised!({Postgrex, conn_opts})

    for sql <- [
          "DROP SCHEMA IF EXISTS #{@schema} CASCADE",
          "DROP SCHEMA IF EXISTS #{@private} CASCADE",
          "CREATE SCHEMA #{@private}",
          "CREATE SCHEMA #{@schema}",
          "CREATE TABLE #{@schema}.users (id int PRIMARY KEY, name text)",
          "CREATE TABLE #{@schema}.orders (id int PRIMARY KEY, user_id int REFERENCES #{@schema}.users(id), note text)",
          "CREATE TABLE #{@schema}.lines (id int PRIMARY KEY, order_id int REFERENCES #{@schema}.orders(id), sku text)",
          "CREATE TABLE #{@schema}.groups (id int PRIMARY KEY, name text)",
          """
          CREATE TABLE #{@schema}.memberships (
            user_id int REFERENCES #{@schema}.users(id),
            group_id int REFERENCES #{@schema}.groups(id),
            PRIMARY KEY (user_id, group_id)
          )
          """,
          "INSERT INTO #{@schema}.users VALUES (1, 'ana'), (2, 'bo'), (3, 'cy')",
          "INSERT INTO #{@schema}.orders VALUES (1, 1, 'a'), (2, 1, 'b'), (3, 1, 'c'), (4, 1, 'd'), (5, 1, 'e'), (6, 2, 'f')",
          "INSERT INTO #{@schema}.lines VALUES (1, 1, 's1'), (2, 1, 's2'), (3, 1, 's3'), (4, 2, 's4'), (5, 6, 's5')",
          "INSERT INTO #{@schema}.groups VALUES (1, 'g1'), (2, 'g2'), (3, 'g3'), (4, 'g4')",
          "INSERT INTO #{@schema}.memberships VALUES (1, 1), (1, 2), (1, 3), (2, 4)",

          # Root relations named like the aliases their own embeds are given.
          "CREATE TABLE #{@schema}.orders_1 (id int PRIMARY KEY, order_id int REFERENCES #{@schema}.orders(id))",
          "CREATE TABLE #{@schema}.orders_x1 (id int PRIMARY KEY, order_id int REFERENCES #{@schema}.orders(id))",
          "CREATE TABLE #{@schema}.orders_n1 (id int PRIMARY KEY, order_id int REFERENCES #{@schema}.orders(id))",
          "CREATE TABLE #{@schema}.orders_o1 (id int PRIMARY KEY, order_id int REFERENCES #{@schema}.orders(id))",
          """
          CREATE TABLE #{@schema}.orders_x2 (
            id int PRIMARY KEY,
            order_id int REFERENCES #{@schema}.orders(id),
            group_id int REFERENCES #{@schema}.groups(id)
          )
          """,
          "INSERT INTO #{@schema}.orders_1 VALUES (10, 1), (11, 6)",
          "INSERT INTO #{@schema}.orders_x1 VALUES (10, 1), (11, NULL)",
          "INSERT INTO #{@schema}.orders_n1 VALUES (10, 1), (11, NULL)",
          "INSERT INTO #{@schema}.orders_o1 VALUES (10, 1), (11, 6)",
          "INSERT INTO #{@schema}.orders_x2 VALUES (10, 1, 2), (11, NULL, 1)",

          # ...and like the alias of the junction of its many-to-many embed.
          "CREATE TABLE #{@schema}.groups_j (id int PRIMARY KEY, side text)",
          """
          CREATE TABLE #{@schema}.gj_links (
            groups_j_id int REFERENCES #{@schema}.groups_j(id),
            group_id int REFERENCES #{@schema}.groups(id),
            PRIMARY KEY (groups_j_id, group_id)
          )
          """,
          "INSERT INTO #{@schema}.groups_j VALUES (1, 'left'), (2, 'right'), (3, 'none')",
          "INSERT INTO #{@schema}.gj_links VALUES (1, 1), (1, 2), (2, 3)",

          # Foreign keys that leave the exposed schema, in both directions.
          "CREATE TABLE #{@private}.teams (id int PRIMARY KEY, name text)",
          "INSERT INTO #{@private}.teams VALUES (1, 'hidden')",
          """
          CREATE TABLE #{@schema}.team_links (
            user_id int REFERENCES #{@schema}.users(id),
            team_id int REFERENCES #{@private}.teams(id),
            PRIMARY KEY (user_id, team_id)
          )
          """,
          "INSERT INTO #{@schema}.team_links VALUES (1, 1)",
          "CREATE TABLE #{@private}.audit (id int PRIMARY KEY, user_id int REFERENCES #{@schema}.users(id))",
          "INSERT INTO #{@private}.audit VALUES (1, 1)",

          # Self-reference.
          "CREATE TABLE #{@schema}.tree (id int PRIMARY KEY, name text, parent_id int REFERENCES #{@schema}.tree(id))",
          "INSERT INTO #{@schema}.tree VALUES (1, 'root', NULL), (2, 'kid1', 1), (3, 'kid2', 1), (4, 'grandkid', 2)",

          # An output alias that is another column's name.
          "CREATE TABLE #{@schema}.people (id int PRIMARY KEY, name text, full_name text, meta jsonb)",
          """
          INSERT INTO #{@schema}.people VALUES
            (1, 'b', 'Zed', '{"k": 2}'), (2, 'a', 'Yan', '{"k": 3}'), (3, 'c', 'Abe', '{"k": 1}')
          """,
          """
          CREATE FUNCTION #{@schema}.all_people() RETURNS SETOF #{@schema}.people
          LANGUAGE sql STABLE AS $$ SELECT * FROM #{@schema}.people $$
          """,
          ~s|CREATE FUNCTION #{@schema}."all people"() RETURNS SETOF #{@schema}.people | <>
            "LANGUAGE sql STABLE AS $$ SELECT * FROM #{@schema}.people $$",
          # a function named like a column of the rows it returns
          """
          CREATE FUNCTION #{@schema}.full_name() RETURNS SETOF #{@schema}.people
          LANGUAGE sql STABLE AS $$ SELECT * FROM #{@schema}.people $$
          """,
          """
          CREATE FUNCTION #{@schema}.all_users() RETURNS SETOF #{@schema}.users
          LANGUAGE sql STABLE AS $$ SELECT * FROM #{@schema}.users ORDER BY id $$
          """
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
        name: :"adv_emb_#{System.unique_integer([:positive])}",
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
    Req.request!([method: method, url: url, retry: false, decode_body: false] ++ opts)
  end

  defp get!(base, path, headers \\ []), do: request!(:get, base <> path, headers: headers)

  defp json(resp), do: Bier.json_library().decode!(resp.body)

  defp ok!(resp) do
    assert resp.status in [200, 206], "got #{resp.status}: #{resp.body}"
    json(resp)
  end

  defp error!(resp, status) do
    assert resp.status == status, "got #{resp.status}: #{resp.body}"
    json(resp)
  end

  defp ids(rows), do: Enum.map(rows, & &1["id"])

  @exact [{"prefer", "count=exact"}]

  # The total of a `Content-Range`, for a request that must succeed.
  defp total(resp) do
    assert resp.status in [200, 206], "got #{resp.status}: #{resp.body}"
    assert [range] = resp.headers["content-range"]
    range |> String.split("/") |> List.last()
  end

  describe "db-max-rows bounds every node of the read tree" do
    # `treeRestrictRange maxRows _ request = pure $ nodeRestrictRange maxRows <$> request`
    test "two levels of embedding", %{capped: capped} do
      path =
        "/users?select=id,orders(id,lines(id))&order=id&orders.order=id&orders.lines.order=id"

      assert ok!(get!(capped, path)) == [
               %{
                 "id" => 1,
                 "orders" => [
                   %{"id" => 1, "lines" => [%{"id" => 1}, %{"id" => 2}]},
                   %{"id" => 2, "lines" => [%{"id" => 4}]}
                 ]
               },
               %{"id" => 2, "orders" => [%{"id" => 6, "lines" => [%{"id" => 5}]}]}
             ]
    end

    test "a to-many spread", %{capped: capped} do
      assert ok!(get!(capped, "/users?select=id,...orders(oid:id)&order=id&orders.order=id")) == [
               %{"id" => 1, "oid" => [1, 2]},
               %{"id" => 2, "oid" => [6]}
             ]
    end

    test "an !inner embed", %{capped: capped} do
      assert ok!(get!(capped, "/users?select=id,orders!inner(id)&order=id&orders.order=id")) == [
               %{"id" => 1, "orders" => [%{"id" => 1}, %{"id" => 2}]},
               %{"id" => 2, "orders" => [%{"id" => 6}]}
             ]
    end

    test "a many-to-many embed", %{capped: capped} do
      assert ok!(get!(capped, "/users?select=id,groups(id)&order=id&groups.order=id")) == [
               %{"id" => 1, "groups" => [%{"id" => 1}, %{"id" => 2}]},
               %{"id" => 2, "groups" => [%{"id" => 4}]}
             ]
    end

    test "beside a Range header", %{capped: capped} do
      path = "/users?select=id,orders(id)&order=id&orders.order=id"

      resp = get!(capped, path, [{"range", "1-9"}])

      assert ok!(resp) == [
               %{"id" => 2, "orders" => [%{"id" => 6}]},
               %{"id" => 3, "orders" => []}
             ]

      assert resp.headers["content-range"] == ["1-2/*"]

      resp = get!(capped, path, [{"range", "0-0"}])
      assert ok!(resp) == [%{"id" => 1, "orders" => [%{"id" => 1}, %{"id" => 2}]}]
      assert resp.headers["content-range"] == ["0-0/*"]
    end

    test "with an exact count of the unbounded set", %{capped: capped} do
      resp = get!(capped, "/users?select=id,orders!inner(id)&order=id", @exact)

      assert ids(ok!(resp)) == [1, 2]
      assert resp.headers["content-range"] == ["0-1/2"]

      resp = get!(capped, "/orders?select=id,users!inner(id)&order=id", @exact)
      assert ids(ok!(resp)) == [1, 2]
      assert resp.headers["content-range"] == ["0-1/6"]
    end

    test "a call's rows and their embeds, GET and POST", %{capped: capped} do
      expected = [
        %{"id" => 1, "orders" => [%{"id" => 1}, %{"id" => 2}]},
        %{"id" => 2, "orders" => [%{"id" => 6}]}
      ]

      path = "/rpc/all_users?select=id,orders(id)&orders.order=id"

      assert ok!(get!(capped, path)) == expected
      assert ok!(request!(:post, capped <> path, json: %{})) == expected
    end
  end

  describe "a null test on an embedded resource" do
    test "under an alias, by the alias", %{base: base} do
      assert ids(ok!(get!(base, "/users?select=id,o:orders()&o=is.null"))) == [3]
      assert ids(ok!(get!(base, "/users?select=id,o:orders()&o=not.is.null&order=id"))) == [1, 2]
    end

    test "under an alias, the relation's own name is no longer the embed", %{base: base} do
      # `addNullEmbedFilters`: `fld == fromMaybe relName relAlias` — an aliased
      # embed answers to its alias only; `orders` is then a column filter on a
      # column `users` does not have.
      body = error!(get!(base, "/users?select=id,o:orders()&orders=is.null"), 400)

      assert body["code"] == "42703"
    end

    test "two levels down", %{base: base} do
      path = "/users?select=id,orders(id,lines())&id=eq.1&orders.order=id"

      assert [%{"orders" => orders}] = ok!(get!(base, path <> "&orders.lines=is.null"))
      assert ids(orders) == [3, 4, 5]

      assert [%{"orders" => orders}] = ok!(get!(base, path <> "&orders.lines=not.is.null"))
      assert ids(orders) == [1, 2]
    end

    test "inside an !inner embed, and its exact count", %{base: base} do
      path = "/users?select=id,orders!inner(id,lines())&order=id&orders.order=id"

      resp = get!(base, path <> "&orders.lines=not.is.null", @exact)

      assert ok!(resp) == [
               %{"id" => 1, "orders" => [%{"id" => 1}, %{"id" => 2}]},
               %{"id" => 2, "orders" => [%{"id" => 6}]}
             ]

      assert total(resp) == "2"
      assert total(get!(base, path <> "&orders.lines=not.is.null&limit=0", @exact)) == "2"

      resp = get!(base, path <> "&orders.lines=is.null", @exact)
      assert ok!(resp) == [%{"id" => 1, "orders" => [%{"id" => 3}, %{"id" => 4}, %{"id" => 5}]}]
      assert total(resp) == "1"
      assert total(get!(base, path <> "&orders.lines=is.null&limit=0", @exact)) == "1"
    end

    test "nested in and=() beside an or()", %{base: base} do
      path = "/users?select=id,orders()&and=(orders.not.is.null,or(id.eq.1,id.eq.3))"

      assert ids(ok!(get!(base, path))) == [1]
      assert total(get!(base, path <> "&limit=0", @exact)) == "1"

      path = "/users?select=id,orders()&not.and=(orders.not.is.null,id.eq.1)&order=id"
      assert ids(ok!(get!(base, path))) == [2, 3]
      assert total(get!(base, path <> "&limit=0", @exact)) == "2"
    end

    test "on a many-to-many embed", %{base: base} do
      assert ids(ok!(get!(base, "/users?select=id,groups()&groups=is.null"))) == [3]
      assert total(get!(base, "/users?select=id,groups()&groups=is.null&limit=0", @exact)) == "1"

      assert total(get!(base, "/users?select=id,groups()&groups=not.is.null&limit=0", @exact)) ==
               "2"
    end

    test "sees the embed after the embed's own filters", %{base: base} do
      path = "/users?select=id,orders()&orders.note=eq.zzz&orders=is.null&order=id"

      assert ids(ok!(get!(base, path))) == [1, 2, 3]
      assert total(get!(base, path <> "&limit=0", @exact)) == "3"

      path = "/users?select=id,orders()&orders.note=eq.f&orders=not.is.null"
      assert ids(ok!(get!(base, path))) == [2]
      assert total(get!(base, path <> "&limit=0", @exact)) == "1"
    end

    test "is planned and estimated without an error", %{base: base} do
      for path <- [
            "/users?select=id,orders!inner(id,lines())&orders.lines=not.is.null",
            "/users?select=id,groups()&groups=is.null",
            "/users?select=id,orders()&and=(orders.not.is.null,or(id.eq.1,id.eq.3))",
            "/tree?select=name,tree!inner(name)"
          ],
          mode <- ["planned", "estimated"],
          suffix <- ["", "&limit=0"] do
        resp = get!(base, path <> suffix, [{"prefer", "count=#{mode}"}])

        assert resp.status in [200, 206],
               "#{mode} #{path}#{suffix}: got #{resp.status}: #{resp.body}"
      end
    end
  end

  describe "the exact count of a page with no rows" do
    test "counts the rows of an !inner many-to-many, a spread, and a two-level chain", %{
      base: base
    } do
      for {path, expected} <- [
            {"/users?select=id,groups!inner(id)", "2"},
            {"/users?select=id,groups!inner(id)&groups.name=eq.g4", "1"},
            {"/orders?select=id,...users!inner(name)&users.name=eq.bo", "1"},
            {"/users?select=id,orders!inner(id,lines!inner(id))", "2"},
            {"/users?select=id,orders!inner(id,lines!inner(id))&orders.lines.sku=eq.s5", "1"},
            {"/users?select=id,orders!inner(id)&orders.or=(id.eq.6,id.eq.99)", "1"}
          ] do
        assert total(get!(base, path, @exact)) == expected, path
        assert total(get!(base, path <> "&limit=0", @exact)) == expected, path <> "&limit=0"
      end
    end

    test "of a call's result is the count of what the function returned", %{base: base} do
      # `mainCall`: the count is taken over the source CTE, before the range.
      resp = get!(base, "/rpc/all_users?limit=0", @exact)

      assert ok!(resp) == []
      assert total(resp) == "3"
    end

    test "of a call's result counts the rows its filters and !inner embeds keep", %{base: base} do
      assert total(get!(base, "/rpc/all_users?id=gt.1&limit=0", @exact)) == "2"
      assert total(get!(base, "/rpc/all_users?select=id,orders!inner(id)&limit=0", @exact)) == "2"
    end

    test "an offset past a call's last row names the real total", %{base: base} do
      resp = get!(base, "/rpc/all_users?offset=5", @exact)
      body = error!(resp, 416)

      assert body["code"] == "PGRST103"
      assert body["details"] == "An offset of 5 was requested, but there are only 3 rows."
      assert resp.headers["content-range"] == ["*/3"]
    end
  end

  describe "a root relation named like an alias its embeds are given" do
    test "<target>_1, with a second level", %{base: base} do
      path =
        "/orders_1?select=id,orders(note,lines(sku))&order=id&orders.lines.order=id&orders.lines.limit=1"

      assert ok!(get!(base, path)) == [
               %{"id" => 10, "orders" => %{"note" => "a", "lines" => [%{"sku" => "s1"}]}},
               %{"id" => 11, "orders" => %{"note" => "f", "lines" => [%{"sku" => "s5"}]}}
             ]
    end

    test "<target>_x1, the alias of an !inner test", %{base: base} do
      path = "/orders_x1?select=id,orders!inner(note)"

      assert ok!(get!(base, path)) == [%{"id" => 10, "orders" => %{"note" => "a"}}]
      assert total(get!(base, path <> "&limit=0", @exact)) == "1"
      assert ok!(get!(base, path <> "&orders.note=eq.zzz")) == []
    end

    test "<target>_x2, the alias of a second !inner test", %{base: base} do
      path = "/orders_x2?select=id,groups!inner(name),orders!inner(note)"

      assert ok!(get!(base, path)) ==
               [%{"id" => 10, "groups" => %{"name" => "g2"}, "orders" => %{"note" => "a"}}]

      assert total(get!(base, path <> "&limit=0", @exact)) == "1"
    end

    test "<target>_n1, the alias of a null test", %{base: base} do
      assert ids(ok!(get!(base, "/orders_n1?select=id,orders()&orders=is.null"))) == [11]
      assert ids(ok!(get!(base, "/orders_n1?select=id,orders()&orders=not.is.null"))) == [10]

      assert total(get!(base, "/orders_n1?select=id,orders()&orders=is.null&limit=0", @exact)) ==
               "1"
    end

    test "<target>_o1, the alias of a related order", %{base: base} do
      assert ok!(get!(base, "/orders_o1?select=id,orders(note)&order=orders(note).desc")) == [
               %{"id" => 11, "orders" => %{"note" => "f"}},
               %{"id" => 10, "orders" => %{"note" => "a"}}
             ]
    end

    test "<target>_j, the alias of a many-to-many junction", %{base: base} do
      assert ok!(get!(base, "/groups_j?select=id,groups(name)&order=id&groups.order=id")) == [
               %{"id" => 1, "groups" => [%{"name" => "g1"}, %{"name" => "g2"}]},
               %{"id" => 2, "groups" => [%{"name" => "g3"}]},
               %{"id" => 3, "groups" => []}
             ]

      assert ids(ok!(get!(base, "/groups_j?select=id,groups!inner(name)&groups.name=eq.g3"))) == [
               2
             ]

      assert ids(ok!(get!(base, "/groups_j?select=id,groups()&groups=is.null"))) == [3]
      assert total(get!(base, "/groups_j?select=id,groups!inner(name)&limit=0", @exact)) == "2"
    end
  end

  describe "a foreign key that leaves the exposed schemas" do
    test "is no relationship as the far side of a junction", %{base: base} do
      body = error!(get!(base, "/users?select=id,teams(*)"), 400)
      assert body["code"] == "PGRST200"

      body = error!(get!(base, "/team_links?select=*,teams(*)"), 400)
      assert body["code"] == "PGRST200"
    end

    test "is no relationship from the hidden side either", %{base: base} do
      assert error!(get!(base, "/users?select=id,audit(*)"), 400)["code"] == "PGRST200"
    end

    test "leaves the junction's exposed side usable", %{base: base} do
      assert ok!(get!(base, "/team_links?select=team_id,users(name)")) ==
               [%{"team_id" => 1, "users" => %{"name" => "ana"}}]

      assert ok!(get!(base, "/users?select=id,team_links(team_id)&id=eq.1")) ==
               [%{"id" => 1, "team_links" => [%{"team_id" => 1}]}]

      assert %{"paths" => %{"/team_links" => _}} = ok!(get!(base, "/"))
    end
  end

  describe "a self-referencing foreign key" do
    test "under !inner, each way", %{base: base} do
      assert ok!(get!(base, "/tree?select=name,tree!inner(name)&order=id&tree.order=id")) == [
               %{"name" => "root", "tree" => [%{"name" => "kid1"}, %{"name" => "kid2"}]},
               %{"name" => "kid1", "tree" => [%{"name" => "grandkid"}]}
             ]

      assert Enum.map(
               ok!(get!(base, "/tree?select=name,parent_id!inner(name)&order=id")),
               & &1["name"]
             ) ==
               ["kid1", "kid2", "grandkid"]

      assert total(get!(base, "/tree?select=name,tree!inner(name)&limit=0", @exact)) == "2"
    end

    test "two levels, each way", %{base: base} do
      assert ok!(get!(base, "/tree?select=name,tree(name,tree(name))&id=eq.1&tree.order=id")) == [
               %{
                 "name" => "root",
                 "tree" => [
                   %{"name" => "kid1", "tree" => [%{"name" => "grandkid"}]},
                   %{"name" => "kid2", "tree" => []}
                 ]
               }
             ]

      assert ok!(
               get!(
                 base,
                 "/tree?select=name,parent:parent_id(name,grand:parent_id(name))&id=eq.4"
               )
             ) == [
               %{
                 "name" => "grandkid",
                 "parent" => %{"name" => "kid1", "grand" => %{"name" => "root"}}
               }
             ]
    end

    test "under a null test", %{base: base} do
      path = "/tree?select=name,tree()&tree=is.null&order=id"

      assert Enum.map(ok!(get!(base, path)), & &1["name"]) == ["kid2", "grandkid"]
      assert total(get!(base, path <> "&limit=0", @exact)) == "2"
    end
  end

  describe "ordering by a column whose name is also an output alias" do
    test "inside an embed", %{base: base} do
      path =
        "/users?select=id,orders(id:note,note:id)&id=eq.1&orders.order=id.desc&orders.limit=2"

      assert ok!(get!(base, path)) == [
               %{
                 "id" => 1,
                 "orders" => [%{"id" => "e", "note" => 5}, %{"id" => "d", "note" => 4}]
               }
             ]
    end

    test "on a call, descending, filtered, paged, by GET and by POST", %{base: base} do
      names = fn resp -> Enum.map(ok!(resp), & &1["name"]) end

      assert names.(get!(base, "/rpc/all_people?select=name:full_name&order=name.desc")) ==
               ["Abe", "Zed", "Yan"]

      # the filter is on the column `name` too: it drops ('b', 'Zed')
      assert names.(get!(base, "/rpc/all_people?select=name:full_name&order=name&name=neq.b")) ==
               ["Yan", "Abe"]

      assert names.(
               get!(base, "/rpc/all_people?select=name:full_name&order=name&limit=1&offset=1")
             ) ==
               ["Zed"]

      assert names.(
               request!(:post, base <> "/rpc/all_people?select=name:full_name&order=name",
                 json: %{}
               )
             ) ==
               ["Yan", "Zed", "Abe"]
    end

    test "on a call whose columns swap names", %{base: base} do
      assert ok!(get!(base, "/rpc/all_users?select=name:id,id:name&order=name.desc")) == [
               %{"name" => 3, "id" => "cy"},
               %{"name" => 2, "id" => "bo"},
               %{"name" => 1, "id" => "ana"}
             ]
    end

    test "on a function whose name needs quoting, or is a column's name", %{base: base} do
      names = fn resp -> Enum.map(ok!(resp), & &1["name"]) end

      assert names.(get!(base, "/rpc/all%20people?select=name:full_name&order=name")) ==
               ["Yan", "Zed", "Abe"]

      assert names.(get!(base, "/rpc/full_name?select=name:full_name&order=name")) ==
               ["Yan", "Zed", "Abe"]

      assert names.(get!(base, "/rpc/full_name?select=name:full_name&order=full_name")) ==
               ["Abe", "Yan", "Zed"]
    end

    test "by a JSON path, on a relation and on a call", %{base: base} do
      params = [select: "meta:full_name", order: "meta->>k.desc"]

      for path <- ["/people", "/rpc/all_people"] do
        resp = request!(:get, base <> path, params: params)
        assert Enum.map(ok!(resp), & &1["meta"]) == ["Yan", "Zed", "Abe"], path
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
