defmodule Bier.QueryParserFollowupsTest do
  use ExUnit.Case, async: true

  alias Bier.QueryParser

  describe "an unquoted field name (upstream's pFieldName)" do
    test "may start with a digit and hold a non-ASCII letter or a $" do
      for name <- ["1", "123abc", "größe", "ñandú", "total$", "$price"] do
        assert {:ok, %{select: [%{kind: :field, column: ^name}]}} =
                 QueryParser.parse_request("select=" <> name)

        assert {:ok, %{order: [%{column: ^name, dir: :desc}]}} =
                 QueryParser.parse_request("order=" <> name <> ".desc")

        assert {:ok, %{filters: [%{column: ^name, op: "eq", value: "x"}]}} =
                 QueryParser.parse_request(name <> "=eq.x")

        assert {:ok, %{filters: [%{logic: :or, children: [%{column: ^name}, %{column: "id"}]}]}} =
                 QueryParser.parse_request("or=(" <> name <> ".eq.x,id.eq.1)")
      end
    end

    test "the quoted form still names the same columns" do
      assert {:ok, %{select: [%{column: "1"}, %{column: "größe"}]}} =
               QueryParser.parse_request(~s(select="1","größe"))
    end

    test "as an alias, an embedded relation and a related order" do
      assert {:ok, %{select: [%{kind: :field, alias: "1st", column: "name"}]}} =
               QueryParser.parse_request("select=1st:name")

      assert {:ok, %{select: [%{kind: :field, alias: "ä", column: "name"}]}} =
               QueryParser.parse_request("select=ä:name")

      assert {:ok, %{select: [%{kind: :embed, target: "übersicht", alias: nil}]}} =
               QueryParser.parse_request("select=übersicht(id)")

      assert {:ok, %{order: [%{relation: "übersicht", column: "id", dir: :desc}]}} =
               QueryParser.parse_request("order=übersicht(id).desc")
    end

    test "a name may still not start with a dash" do
      assert {:error, _} = QueryParser.parse_request("select=-a")
      assert {:error, _} = QueryParser.parse_request("order=-a.desc")
      assert {:error, _} = QueryParser.parse_request("-a=eq.1")
    end
  end

  describe "a parameter with no = sign" do
    test "is not a filter, a logic tree, an order or a range" do
      assert {:ok, %{select: [%{column: "id"}], filters: [], order: [%{column: "id"}]}} =
               QueryParser.parse_request("select=id&order=id&flag")

      assert {:ok, %{filters: [], order: [], limit: nil, has_limit: false, embed_limits: limits}} =
               QueryParser.parse_request("and&order&limit&tags.limit")

      assert limits == %{}
    end

    test "does not take a later occurrence with it" do
      assert {:ok, %{filters: [%{column: "id", op: "eq", value: "1"}]}} =
               QueryParser.parse_request("id&id=eq.1")
    end

    test "as the first select, columns or on_conflict, leaves the parameter absent" do
      assert {:ok, %{select: [:star]}} = QueryParser.parse_request("select&select=id")
      assert {:ok, %{columns: nil}} = QueryParser.parse_request("columns&columns=a")
      assert {:ok, %{on_conflict: nil}} = QueryParser.parse_request("on_conflict")
    end

    test "is not the same as an empty value" do
      assert {:error, :unprocessable_filter} = QueryParser.parse_request("flag=")
      assert {:error, :blank_columns} = QueryParser.parse_request("columns=")
    end

    # An empty segment is a pair with no `=` and an empty key.
    test "an empty segment, from a trailing or a doubled &, is no parameter either" do
      assert {:ok, %{select: [%{column: "id"}], filters: []}} =
               QueryParser.parse_request("select=id&")

      assert {:ok, %{filters: [%{column: "id", op: "eq", value: "1"}], order: [%{column: "id"}]}} =
               QueryParser.parse_request("id=eq.1&&order=id")
    end
  end
end
