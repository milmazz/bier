defmodule Bier.RequestParsingCostTest do
  @moduledoc """
  Parsing a request costs time in proportion to its size, whatever it contains.

  Several parsers re-scanned or re-copied what they had already seen, so their
  cost grew with the square of the input — and the input is the client's:

    * `select` and logic trees are parsed by recursive descent that re-scans the
      remainder at every level, so the cost was nesting depth × length. A 10 kB
      URL of `a(a(a(…` took over a second of CPU; a 40 kB one (HTTP/2), eighteen.
    * an `order` term tried every `)` in it as the end of a related order,
      slicing the whole term each time;
    * a repeated query-string key, a repeated RPC argument and the column list
      of a bulk insert were each built by appending to a list.

  Nesting is now limited (`Bier.QueryParser.max_nesting/0`) and the rest are
  linear.

  The tests compare the WORK done on an input with the work done on one four
  times its size, counted in reductions — the VM's own unit of work — rather
  than wall-clock time, so they do not depend on how fast or how busy the
  machine is. Linear work quadruples; quadratic work grows sixteen-fold.
  """
  use ExUnit.Case, async: true

  alias Bier.QueryParser

  # Reductions spent running `fun`, in a process of its own so that neither the
  # test process's garbage collection nor its mailbox is in the count.
  defp reductions(fun) do
    task =
      Task.async(fn ->
        {:reductions, before} = Process.info(self(), :reductions)
        fun.()
        {:reductions, after_run} = Process.info(self(), :reductions)
        after_run - before
      end)

    Task.await(task, 120_000)
  end

  # Linear work quadruples when the input does; 8x leaves room for noise and
  # for an n·log n term, and is far below the 16x of quadratic work.
  defp assert_linear(build, run, n \\ 2_000) do
    small = reductions(fn -> run.(build.(n)) end)
    large = reductions(fn -> run.(build.(n * 4)) end)

    assert large < small * 8,
           "work grew #{Float.round(large / small, 1)}x for a 4x larger input " <>
             "(#{small} -> #{large} reductions)"
  end

  defp nested_select(depth),
    do: "select=" <> String.duplicate("a(", depth) <> "b" <> String.duplicate(")", depth)

  defp nested_logic(depth),
    do:
      "and=(" <>
        String.duplicate("not.and(", depth) <> "a.eq.1" <> String.duplicate(")", depth) <> ")"

  describe "nesting is limited" do
    test "a select nested as deep as the limit parses" do
      assert {:ok, %{select: [%{kind: :embed}]}} =
               QueryParser.parse_request(nested_select(QueryParser.max_nesting()))
    end

    test "a select nested deeper is refused before it is parsed" do
      assert {:error, {:nesting_too_deep, "select"}} =
               QueryParser.parse_request(nested_select(QueryParser.max_nesting() + 1))
    end

    test "a logic tree nested deeper is refused, under any of its keys" do
      deep = String.duplicate("(", QueryParser.max_nesting() + 1) <> "a.eq.1"

      for key <- ["and", "or", "not.and", "not.or", "tasks.or", "tasks.not.and"] do
        assert {:error, {:nesting_too_deep, ^key}} = QueryParser.parse_request(key <> "=" <> deep)
      end
    end

    test "a logic tree nested as deep as the limit parses" do
      assert {:ok, %{filters: [_]}} =
               QueryParser.parse_request(nested_logic(QueryParser.max_nesting() - 1))
    end

    test "parentheses in an ordinary filter value are not nesting" do
      value = String.duplicate("(", 500)

      assert {:ok, %{filters: [%{value: ^value}]}} =
               QueryParser.parse_request("name=eq." <> value)
    end

    test "refusing costs no more than reading the parameter" do
      assert_linear(&nested_select/1, &QueryParser.parse_request/1)
      assert_linear(&nested_logic/1, &QueryParser.parse_request/1)
    end
  end

  describe "parsing is linear in" do
    test "the length of a field name, ASCII or not" do
      assert_linear(
        fn n -> "select=" <> String.duplicate("ö", n) end,
        &QueryParser.parse_request/1
      )

      assert_linear(fn n -> String.duplicate("9", n) <> "=eq.1" end, &QueryParser.parse_request/1)

      assert_linear(
        fn n -> "order=" <> String.duplicate("$", n) <> ".desc" end,
        &QueryParser.parse_request/1
      )
    end

    test "the closing parentheses of an order term" do
      build = fn n -> "order=a(" <> String.duplicate(")", n) <> "!" end

      assert_linear(build, &QueryParser.parse_request/1)
    end

    test "a related order still parses, with and without modifiers" do
      assert {:ok, %{order: [%{relation: "clients", column: "name", dir: :asc}]}} =
               QueryParser.parse_request("order=clients(name)")

      assert {:ok, %{order: [%{relation: "clients", column: "name", dir: :desc, nulls: :last}]}} =
               QueryParser.parse_request("order=clients(name).desc.nullslast")
    end

    test "the casts of an aggregate term" do
      build = fn n -> "select=a.sum()" <> String.duplicate("::a)", n) end

      assert_linear(build, &QueryParser.parse_request/1)
    end

    test "an aggregate's result cast still parses, and only the last `::` is it" do
      assert {:ok, %{select: [%{kind: :agg, fun: "sum", cast: "text", input_cast: nil}]}} =
               QueryParser.parse_request("select=a.sum()::text")

      assert {:ok, %{select: [%{kind: :agg, fun: "sum", cast: "text", input_cast: "int"}]}} =
               QueryParser.parse_request("select=a::int.sum()::text")

      assert QueryParser.peel_agg_cast("a.sum()::text") == {"text", "a.sum()"}
      assert QueryParser.peel_agg_cast("a.sum()") == {nil, "a.sum()"}
      assert QueryParser.peel_agg_cast("a::int.sum()") == {nil, "a::int.sum()"}
    end

    test "the repetitions of one query-string key" do
      build = fn n -> Enum.map_join(1..n, "&", fn i -> "id=gt.#{i}" end) end

      assert_linear(build, &QueryParser.parse_request/1)
    end

    test "repeated keys keep their order" do
      assert {:ok, %{filters: filters}} = QueryParser.parse_request("id=gt.1&id=lt.5&id=neq.3")

      # One ANDed filter per occurrence, accumulated last-first as before.
      assert Enum.map(filters, & &1.value) == ["3", "5", "1"]

      # `order` takes the FIRST occurrence (upstream's `foldr addOrderToNode`),
      # so the order of a repeated key shows.
      assert {:ok, %{order: [%{column: "a"}]}} =
               QueryParser.parse_request("order=a&order=b&order=c")
    end

    test "the repetitions of one RPC argument" do
      build = fn n -> List.duplicate({"v", "x"}, n) end

      assert_linear(build, &Bier.Rpc.repeated_args/1)
    end

    test "repeated RPC arguments keep their order" do
      assert Bier.Rpc.repeated_args([{"a", "1"}, {"b", "x"}, {"a", "2"}, {"a", "3"}]) ==
               %{"a" => {:list, ["1", "2", "3"]}, "b" => {:scalar, "x"}}
    end

    test "the keys of a bulk insert's rows" do
      relation = fn n -> %{name: "t", columns: for(i <- 1..n, do: %{name: "c#{i}"})} end
      row = fn n -> Map.new(1..n, fn i -> {"c#{i}", i} end) end

      build = fn n -> {[row.(n), row.(n)], relation.(n)} end

      run = fn {rows, relation} ->
        Bier.Mutation.resolve_columns(%{columns: nil}, rows, relation)
      end

      assert_linear(build, run)
    end

    test "a bulk insert's columns are still the rows' keys, first seen first" do
      relation = %{name: "t", columns: [%{name: "a"}, %{name: "b"}, %{name: "c"}]}

      assert {:ok, columns} =
               Bier.Mutation.resolve_columns(
                 %{columns: nil},
                 [%{"a" => 1, "b" => 2}, %{"b" => 3, "c" => 4}],
                 relation
               )

      assert columns == ["a", "b", "c"]
    end
  end
end
