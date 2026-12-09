defmodule Bier.IntrospectionTest do
  use ExUnit.Case, async: false

  setup_all do
    opts = Bier.ConformanceServer.base_opts()
    conn_opts = Keyword.take(opts, [:hostname, :port, :database, :username, :password])
    {:ok, conn} = Postgrex.start_link(conn_opts)
    %{conn: conn}
  end

  test "captures column comments, enum labels, char maxLength, relation comment", %{conn: conn} do
    rels = Bier.Introspection.run(conn, ["test"])

    child = rels[{"test", "child_entities"}]
    assert child.comment == "child_entities comment"
    id = Enum.find(child.columns, &(&1.name == "id"))
    assert id.comment == "child_entities id comment"

    menagerie = rels[{"test", "menagerie"}]
    enum_col = Enum.find(menagerie.columns, &(&1.name == "enum"))
    assert enum_col.enum_labels == ["foo", "bar"]
    assert enum_col.type == "test.enum_menagerie_type"

    types = rels[{"test", "openapi_types"}]
    a_char = Enum.find(types.columns, &(&1.name == "a_character"))
    assert a_char.max_length == 1
    a_varchar = Enum.find(types.columns, &(&1.name == "a_character_varying"))
    assert a_varchar.max_length == nil
  end

  test "captures function comment, volatility, and arg flags", %{conn: conn} do
    fns = Bier.Introspection.functions(conn, ["test"])
    [varied | _] = fns[{"test", "varied_arguments_openapi"}]
    assert is_binary(varied.comment)
    assert varied.comment =~ "An RPC function"
    assert varied.volatility == :immutable
    # args carry name/type/variadic?/has_default?
    assert Enum.all?(varied.args, &Map.has_key?(&1, :variadic?))
    assert Enum.all?(varied.args, &Map.has_key?(&1, :has_default?))
  end

  test "functions/2 keeps a single composite argument only when it is named", %{conn: conn} do
    refute Map.has_key?(Bier.Introspection.functions(conn, ["test"]), {"test", "always_true"})

    assert [%{args: [%{name: "r"}]}] =
             Bier.Introspection.functions(conn, ["operators"])[{"operators", "always_true"}]
  end

  test "functions/2 carries the base type of a returned domain", %{conn: conn} do
    fns = Bier.Introspection.functions(conn, ["test"])

    assert [%{ret_base_type: "bytea"}] = fns[{"test", "ret_any_mt"}]
    assert [%{ret_base_type: "text"}] = fns[{"test", "tsv_final"}]
    assert [%{ret_base_type: "jsonb"}] = fns[{"test", "geo2json_final"}]
    assert [%{ret_base_type: nil}] = fns[{"test", "get_lines"}]
  end

  test "schema_comment/2 returns the test schema COMMENT", %{conn: conn} do
    assert Bier.Introspection.schema_comment(conn, "test") =~ "My API title"
    assert Bier.Introspection.schema_comment(conn, "nonexistent_schema_xyz") == nil
  end

  test "privileges/3 reflects role grants", %{conn: conn} do
    anon = Bier.Introspection.privileges(conn, ["test"], "postgrest_test_anonymous")
    author = Bier.Introspection.privileges(conn, ["test"], "postgrest_test_author")

    refute anon.relations[{"test", "authors_only"}].select?
    assert author.relations[{"test", "authors_only"}].select?

    refute anon.functions[{"test", "privileged_hello"}].execute?
    assert author.functions[{"test", "privileged_hello"}].execute?

    # a broadly-granted relation is visible to anon
    assert anon.relations[{"test", "child_entities"}].select?
  end
end
