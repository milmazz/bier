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
end
