defmodule Bier.QueryParserPropertyTest do
  @moduledoc """
  Properties of `Bier.QueryParser` over generated input.

  The conformance suite pins what PostgREST v16.6 does on the inputs someone
  wrote down. These properties cover the ones nobody wrote down: StreamData
  generates query strings and their parts, and each property states an
  invariant that must hold for all of them.

  The parser's precondition is valid UTF-8. `Bier.Plugs.ActionController` runs
  `Bier.QueryString.validate/1` before it parses and answers anything else with
  the 500 `PGRSTX00` envelope, so every generator here produces only input
  `validate/1` accepts, or the property is written as an implication on it.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Bier.QueryParser, as: P

  # The `@reserved` keys of the template: never a filter column.
  @reserved ~w(select order limit offset on_conflict columns and or not)

  # Words the grammar gives meaning to somewhere. Each parses as a plain column
  # name in `select`, in `order` and as a filter key, and `ident/0` alone would
  # practically never produce one.
  @keywords ~w(asc desc nullsfirst nullslast count sum avg max min is in eq
               null true any all inner left)

  # ---- generators ----------------------------------------------------------
  #
  # `noise/0`, `ident/0` and `kw_ident/0` only produce valid UTF-8, and never
  # `&`, `=`, `+`, `%`, a bare `-`, an uppercase letter after the first
  # character, or a newline. `raw_qs/0`, `logic_value/0` and the alphabet of
  # P8 exist to produce exactly what they leave out.

  # Grammar-adjacent noise. Far better at finding crashes than random bytes,
  # because it keeps landing on the parser's metacharacters.
  defp noise do
    [
      ~w|( ) , . : " ! -> ->> { } [ ] :: * \\ not and or eq in is asc desc|,
      ["a", "b_1", "tasks", "42", " ", "é", "😀"]
    ]
    |> List.flatten()
    |> member_of()
    |> list_of(max_length: 30)
    |> map(&Enum.join/1)
  end

  # A plain unquoted identifier with no spaces or hyphens, so it is valid in
  # every position (select, filter key, order).
  defp ident do
    gen all head <- member_of(Enum.concat([?a..?z, ?A..?Z, [?_]])),
            tail <- string(Enum.concat([?a..?z, ?0..?9, [?_]]), max_length: 10) do
      <<head>> <> tail
    end
  end

  defp kw_ident, do: frequency([{3, ident()}, {1, member_of(@keywords)}])

  # A column usable as a filter key: anything but a reserved key.
  defp filter_col, do: filter(kw_ident(), &(&1 not in @reserved))

  # A query string with its structure left raw: separators, pluses and
  # percent-escapes land wherever the generator puts them, including escapes
  # that are malformed (`%zz`, `%2`) or that decode to invalid UTF-8 (`%E9`,
  # a lone `%C3`). Not every result passes `validate/1`; see P1.
  defp raw_qs do
    [
      ~w(& = + % %2 %zz %25 %26 %3D %2B %C3%A9 %E9 %C3),
      ~w(select order limit offset and or not . , \( \) " : eq a b_1 42),
      ["é", " "]
    ]
    |> List.flatten()
    |> member_of()
    |> list_of(max_length: 30)
    |> map(&Enum.join/1)
  end

  # A logic tree's value has to start with `(` and end with `)` to get past
  # `strip_outer_parens/1`; plain noise does so about once in a thousand.
  defp logic_value, do: map(noise(), &("(" <> &1 <> ")"))

  defp pair(key, value), do: URI.encode_www_form(key) <> "=" <> URI.encode_www_form(value)

  # ---- P1: totality --------------------------------------------------------
  #
  # For every query string `Bier.QueryString.validate/1` accepts,
  # `parse_request/1` returns `{:ok, plan}` or `{:error, reason}` and never
  # raises, and the reason is one `Bier.Plugs.FallbackController` renders as a
  # client error. An unknown reason would fall through to a 500.

  defp known_reason?(reason)
       when reason in [
              :unprocessable_filter,
              :bad_logic,
              :bad_limit,
              :bad_offset,
              :negative_limit,
              :blank_columns
            ],
       do: true

  defp known_reason?({:select_parse, _, _, _}), do: true
  defp known_reason?({:order_parse, _, _, _}), do: true
  defp known_reason?({:nesting_too_deep, _}), do: true
  defp known_reason?({:logic_parse, _}), do: true
  defp known_reason?(_), do: false

  defp assert_total(result) do
    case result do
      {:ok, %{}} -> :ok
      {:error, reason} -> assert known_reason?(reason), "unknown error reason #{inspect(reason)}"
      other -> flunk("parse_request returned #{inspect(other)}")
    end
  end

  @plain_keys ~w(select order limit offset and or columns on_conflict)

  @logic_keys ~w(and or not.and not.or)
  @embed_keys ~w(order limit offset)

  # A key that reaches the logic-tree and embed code: a logic key, at the top
  # level or scoped to a relation, or an embed-scoped `order`/`limit`/`offset`.
  # Logic keys get a `(…)` value, the others noise.
  defp logic_or_embed_pair do
    gen all rel <- one_of([constant("t"), ident()]),
            {key, value_gen} <-
              one_of([
                map(member_of(@logic_keys), &{&1, logic_value()}),
                map(member_of(@logic_keys), &{rel <> "." <> &1, logic_value()}),
                map(member_of(@embed_keys), &{rel <> "." <> &1, noise()})
              ]),
            value <- value_gen do
      {key, value}
    end
  end

  property "P1 parse_request is total on plain keys and noise" do
    check all key <- one_of([member_of(@plain_keys), noise()]),
              val <- noise(),
              max_runs: 500 do
      assert_total(P.parse_request(pair(key, val)))
    end
  end

  property "P1 parse_request is total on logic and embed-scoped keys" do
    check all {key, val} <- logic_or_embed_pair(), max_runs: 500 do
      assert_total(P.parse_request(pair(key, val)))
    end
  end

  # Several parameters, with keys drawn from a small pool so the same key
  # often comes twice: a repeated embed logic key has crashed before (see the
  # comment above `reduce_embed_filters/1`).
  property "P1 parse_request is total on several parameters, keys repeated" do
    one =
      one_of([
        logic_or_embed_pair(),
        tuple({member_of(@plain_keys), noise()}),
        tuple({filter_col(), map(noise(), &("eq." <> &1))})
      ])

    check all pairs <- list_of(one, min_length: 2, max_length: 6),
              dup <- member_of(pairs),
              max_runs: 300 do
      qs = Enum.map_join(pairs ++ [dup], "&", fn {k, v} -> pair(k, v) end)
      assert_total(P.parse_request(qs))
    end
  end

  property "P1 parse_request is total on any raw query string validate/1 accepts" do
    check all qs <- raw_qs(), max_runs: 500 do
      if Bier.QueryString.validate(qs) == :ok, do: assert_total(P.parse_request(qs))
    end
  end

  # The public functions that take a string do not share a return shape
  # (`:error`, `nil`, booleans and bare 2-tuples are all normal), so the check
  # is only that each call returns. Every function sees every string.
  property "P1 the public leaf functions never raise on valid UTF-8" do
    check all s <- one_of([noise(), string(:utf8, max_length: 20)]), max_runs: 500 do
      for fun <- [
            &P.parse_select_tree/1,
            &P.parse_json_path/1,
            &P.split_op_value/1,
            &P.parse_embed_parts/1,
            &P.split_agg_call/1,
            &P.parse_scalar_select/1,
            &P.parse_order_term/1,
            &P.split_alias/1,
            &P.peel_agg_cast/1,
            &P.logic_prefix/1,
            &P.embed?/1,
            &P.aggregate?/1,
            &P.order_error/1,
            &P.parse_filter_expr(&1, &1),
            &P.parse_filter_expr("a", &1)
          ] do
        fun.(s)
      end
    end
  end

  # ---- P2: the splitters are lossless --------------------------------------
  #
  # Both splitters only ever remove their separator, so joining the parts with
  # it restores the input. True by construction today; this guards a rewrite
  # that starts trimming or dropping.

  property "P2 split_top_commas loses nothing" do
    check all s <- noise(), max_runs: 500 do
      assert s |> P.split_top_commas() |> Enum.join(",") == s
    end
  end

  property "P2 split_key loses nothing" do
    check all s <- noise(), max_runs: 500 do
      assert s |> P.split_key() |> Enum.join(".") == s
    end
  end

  # ---- P4: filter values are opaque ----------------------------------------
  #
  # Whatever follows the operator comes back byte for byte: a value is data and
  # the parser never reinterprets it (see `docs/injection_safety.md`). There is
  # no operator list at this level, so any run of `a-z` but `not` (which is
  # peeled off as the negation) is an operator here. Logic trees are out:
  # their members are trimmed, so a value's trailing space would not survive.

  defp filter_opval do
    gen all op <- filter(string(?a..?z, min_length: 1, max_length: 6), &(&1 != "not")),
            modifier <-
              one_of([
                constant(nil),
                string(Enum.concat(?a..?z, [?_]), min_length: 1, max_length: 8)
              ]),
            negate <- boolean(),
            value <- one_of([noise(), string(:utf8, max_length: 20)]) do
      opval =
        if(negate, do: "not.", else: "") <>
          op <> if(modifier, do: "(" <> modifier <> ")", else: "") <> "." <> value

      {opval, %{json_path: [], op: op, modifier: modifier, negate: negate, value: value}}
    end
  end

  property "P4 parse_filter_expr returns the value verbatim" do
    check all col <- kw_ident(), {opval, expected} <- filter_opval(), max_runs: 500 do
      assert P.parse_filter_expr(col, opval) == {:ok, Map.put(expected, :column, col)}
    end
  end

  # The same through the whole request, where the value has been
  # percent-encoded and decoded on the way: `&`, `=`, `+` and `%` included.
  property "P4 a filter's value survives the whole request" do
    check all col <- filter_col(),
              {opval, expected} <- filter_opval(),
              extra <- member_of(["&", "=", "+", "%", "%20", ""]),
              max_runs: 500 do
      opval = opval <> extra
      expected = %{expected | value: expected.value <> extra}

      assert {:ok, %{filters: [filter]}} = P.parse_request(pair(col, opval))
      assert filter == Map.put(expected, :column, col)
    end
  end

  # ---- P8: agreement with the documented regex -----------------------------
  #
  # `valid_identifier?/1` documents its own regular expression; the generated
  # parser must agree with it. `ident/0` and `noise/0` cannot tell the two apart
  # where they could differ (hyphens, uppercase after the first character, a
  # trailing newline), so this alphabet puts those in, and the third branch
  # ends an otherwise valid name on one of them: from the alphabet alone a
  # trailing newline after a valid name comes about twice in a thousand.
  # `\A…\z`, not `^…$`: `$` would accept a trailing newline.

  property "P8 valid_identifier? agrees with its documented regex" do
    alphabet = Enum.concat([?a..?z, ?A..?Z, ?0..?9, [?_, ?\s, ?-, ?\n, ?., ?", ?é]])

    valid_then_odd =
      gen all name <- ident(),
              middle <- string([?A..?Z, ?-, ?\s], max_length: 3),
              last <- member_of(["", "\n", "-", " ", "."]) do
        name <> middle <> last
      end

    check all s <-
                one_of([
                  string(alphabet, max_length: 12),
                  string(:ascii, max_length: 12),
                  valid_then_odd
                ]),
              max_runs: 1000 do
      assert P.valid_identifier?(s) == Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_ -]*\z/, s)
    end
  end
end
