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

  The round-trip (P5) covers fields with an alias, a json path and a cast,
  embeds nested three deep, `order` terms with their direction and nulls
  modifiers, and `limit`/`offset`. It leaves out the star in its three
  spellings, aggregates, spreads (`...rel`), hints (`rel!hint`),
  `!inner`/`!left`, embedded filters, orders and ranges, and logic trees. It
  also leaves out every name that is not a plain identifier (quoted names,
  and names with a space, a hyphen or a non-ASCII letter), related order
  terms (`rel(col).desc`) and whitespace around a field.

  A failing property prints a seed; `mix test --seed N` reproduces it.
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
  # level or scoped to a relation, an embed-scoped `order`/`limit`/`offset`,
  # or an embed-scoped column filter (`rel.col=eq.…`). Each gets a well-formed
  # value half the time and noise (`(…)`-shaped for the logic keys) otherwise;
  # with noise alone, under one request in fifty parsed and the code past the
  # first error was hardly reached.
  defp logic_or_embed_pair do
    logic = one_of([logic_value(), good_logic()])

    embed_value = %{
      "order" => one_of([noise(), kw_ident(), map(kw_ident(), &(&1 <> ".desc"))]),
      "limit" => one_of([noise(), map(integer(-2..100), &Integer.to_string/1)]),
      "offset" => one_of([noise(), map(integer(-2..100), &Integer.to_string/1)])
    }

    gen all rel <- one_of([constant("t"), ident()]),
            {key, value_gen} <-
              one_of([
                map(member_of(@logic_keys), &{&1, logic}),
                map(member_of(@logic_keys), &{rel <> "." <> &1, logic}),
                map(member_of(@embed_keys), &{rel <> "." <> &1, embed_value[&1]}),
                map(filter_col(), &{rel <> "." <> &1, map(noise(), fn v -> "eq." <> v end)})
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

  # ---- P3: the splitters respect nesting and quotes ------------------------
  #
  # Segments that hold no top-level separator, joined with it, split back into
  # exactly those segments. The two splitters read quoting differently:
  # `split_top_commas/1` toggles on every `"`, `split_key/1` honours a
  # backslash escape inside quotes, so each generator stays inside the dialect
  # of the function it feeds. Left out on purpose:
  #
  #   * an unmatched `)`: it takes the depth below zero, so no later comma
  #     splits (`split_top_commas("a),b")` is `["a),b"]`);
  #   * an escaped quote before a comma. `split_top_commas/1` toggles on the
  #     `"` of `\"` and splits inside the quoted name, so `select="a\",b"` is a
  #     parse error while `select="a,b"` and `select="a\"b"` parse. Not yet
  #     compared with PostgREST v16.6 (`QueryParams.hs`), so not known to be a
  #     bug; settle it there before anything in `lib/` changes. Tracked in
  #     https://github.com/milmazz/bier/issues/204.

  # Quoted text holding the separator, with no `"` or `\` inside.
  defp quoted_with(sep) do
    [sep, "a", "b_1", " ", "(", ")", "{", "}", "[", "]", ",", ".", "é"]
    |> member_of()
    |> list_of(max_length: 8)
    |> map(&("\"" <> Enum.join(&1) <> "\""))
  end

  # A `split_top_commas/1` segment: a name, a quoted value holding a comma, or
  # a name followed by a balanced `(…)`, `{…}` or `[…]` group whose members
  # are segments one level shallower.
  defp comma_segment(0), do: one_of([kw_ident(), quoted_with(",")])

  defp comma_segment(depth) do
    group =
      gen all name <- one_of([kw_ident(), map(kw_ident(), &(&1 <> "->"))]),
              {open, close} <- member_of([{"(", ")"}, {"{", "}"}, {"[", "]"}]),
              members <- list_of(comma_segment(depth - 1), min_length: 1, max_length: 3) do
        name <> open <> Enum.join(members, ",") <> close
      end

    one_of([comma_segment(0), group])
  end

  property "P3 split_top_commas splits only on top-level, unquoted commas" do
    check all segments <- list_of(comma_segment(2), min_length: 1, max_length: 5),
              max_runs: 300 do
      assert segments |> Enum.join(",") |> P.split_top_commas() == segments
    end
  end

  # A `split_key/1` segment: a name, or a quoted name holding dots and maybe a
  # backslash-escaped quote.
  defp dot_segment do
    quoted =
      [".", "a", "b_1", " ", ",", "\\\"", "\\\\", "é"]
      |> member_of()
      |> list_of(max_length: 8)
      |> map(&("\"" <> Enum.join(&1) <> "\""))

    one_of([kw_ident(), quoted])
  end

  property "P3 split_key splits only on unquoted dots" do
    check all segments <- list_of(dot_segment(), min_length: 1, max_length: 5), max_runs: 300 do
      assert segments |> Enum.join(".") |> P.split_key() == segments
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

  # ---- P5: round-trip from a generated plan --------------------------------
  #
  # There is no printer in `lib/`, so this carries a small one: generate the
  # parser's own node shapes, print them as a query string, parse that, and
  # compare with plain equality. The printer is a second statement of the
  # grammar, so a failure here may be the printer's fault; check that first.

  defp json_path do
    list_of(
      tuple(
        {member_of([:arrow, :arrow_text]),
         one_of([ident(), map(integer(0..20), &Integer.to_string/1)])}
      ),
      max_length: 3
    )
  end

  defp print_path(path) do
    Enum.map_join(path, fn
      {:arrow, key} -> "->" <> key
      {:arrow_text, key} -> "->>" <> key
    end)
  end

  defp field_node do
    gen all alias_name <- one_of([constant(nil), kw_ident()]),
            column <- kw_ident(),
            path <- json_path(),
            cast <- one_of([constant(nil), member_of(~w(text int bigint jsonb numeric))]) do
      %{kind: :field, alias: alias_name, column: column, json_path: path, cast: cast}
    end
  end

  # Embeds nest to `depth` levels at most. Aliases and targets draw on the
  # keywords too: `count(a)` and `sum:max(x)` are embeds, not aggregates.
  defp select_node(0), do: field_node()

  defp select_node(depth) do
    embed =
      gen all alias_name <- one_of([constant(nil), kw_ident()]),
              target <- kw_ident(),
              select <- list_of(select_node(depth - 1), min_length: 1, max_length: 3) do
        %{
          kind: :embed,
          alias: alias_name,
          target: target,
          hint: nil,
          join: nil,
          spread: false,
          empty: false,
          select: select
        }
      end

    frequency([{3, field_node()}, {1, embed}])
  end

  defp print_alias(nil), do: ""
  defp print_alias(name), do: name <> ":"

  defp print_select(nodes), do: Enum.map_join(nodes, ",", &print_node/1)

  defp print_node(%{kind: :field} = f) do
    cast = if f.cast, do: "::" <> f.cast, else: ""
    print_alias(f.alias) <> f.column <> print_path(f.json_path) <> cast
  end

  defp print_node(%{kind: :embed} = e) do
    print_alias(e.alias) <> e.target <> "(" <> print_select(e.select) <> ")"
  end

  # `a` and `a.asc` are the same node, so the printer picks either.
  defp order_term do
    gen all column <- kw_ident(),
            path <- json_path(),
            dir <- member_of([:asc, :desc]),
            nulls <- member_of([:default, :first, :last]),
            spell_asc <- boolean() do
      dir_text =
        case dir do
          :desc -> ".desc"
          :asc -> if spell_asc, do: ".asc", else: ""
        end

      nulls_text = %{default: "", first: ".nullsfirst", last: ".nullslast"}[nulls]

      {column <> print_path(path) <> dir_text <> nulls_text,
       %{column: column, json_path: path, dir: dir, nulls: nulls}}
    end
  end

  # A non-negative integer, sometimes with leading zeros, with no upper bound.
  defp count do
    gen all n <-
              one_of([
                integer(0..1000),
                map(positive_integer(), &(&1 * 10_000_000_000_000_000_000))
              ]),
            zeros <- integer(0..2) do
      {String.duplicate("0", zeros) <> Integer.to_string(n), n}
    end
  end

  property "P5 select, order, limit and offset round-trip" do
    check all select <- list_of(select_node(3), min_length: 1, max_length: 4),
              terms <- list_of(order_term(), max_length: 3),
              limit <- one_of([constant(nil), count()]),
              offset <- one_of([constant(nil), count()]),
              max_runs: 300 do
      params =
        [{"select", print_select(select)}] ++
          if(terms == [], do: [], else: [{"order", Enum.map_join(terms, ",", &elem(&1, 0))}]) ++
          if(limit, do: [{"limit", elem(limit, 0)}], else: []) ++
          if(offset, do: [{"offset", elem(offset, 0)}], else: [])

      assert {:ok, plan} = P.parse_request(qs(params))
      assert plan.select == select
      assert plan.order == Enum.map(terms, &elem(&1, 1))
      assert plan.limit == (limit && elem(limit, 1))
      assert plan.offset == (offset && elem(offset, 1))
      assert plan.has_limit == (limit != nil)
      assert plan.has_offset == (offset != nil)
    end
  end

  # ---- P6: the nesting bound is exact -------------------------------------
  #
  # The plain boundary (a tower of embeds or groups `max_nesting/0` deep parses,
  # one deeper is refused) is pinned in `request_parsing_cost_test.exs`. What
  # this pins is the rule itself, on input that is not a neat tower, stated as a
  # model: one pass over the value, `(` adds one, `)` subtracts one but never
  # below zero, every other byte is ignored, and the parameter is refused when
  # a `(` is met with the count already at the limit. So parentheses inside
  # quotes count, a `)` at depth zero is not credit, and siblings do not add up.

  defp model_too_deep?(value) do
    value
    |> String.graphemes()
    |> Enum.reduce_while(0, fn
      "(", depth when depth >= 32 -> {:halt, :deep}
      "(", depth -> {:cont, depth + 1}
      ")", depth -> {:cont, max(depth - 1, 0)}
      _other, depth -> {:cont, depth}
    end) == :deep
  end

  # The model walks graphemes and the parser bytes. They agree because `(` and
  # `)` are single bytes that no multi-byte character contains; `é` and `😀`
  # are here to hold the model to "every other byte is ignored".
  defp paren_soup do
    [
      {6, constant("(")},
      {2, constant(")")},
      {2, constant("a")},
      {1, constant(",")},
      {1, constant("\"")},
      {1, member_of(["é", "😀"])}
    ]
    |> frequency()
    |> list_of(max_length: 120)
    |> map(&Enum.join/1)
  end

  # Soup alone reaches the limit only once it is about a hundred characters
  # long, which the first hundred runs never are, so half the values open with
  # a tower that ends within two of the limit on either side.
  defp parens do
    tower =
      gen all height <- integer(30..34), rest <- paren_soup() do
        String.duplicate("(", height) <> rest
      end

    one_of([paren_soup(), tower])
  end

  # A plain filter key that looks like a logic key from the end: only a last
  # segment that is exactly `and` or `or` makes a key nested, so `color`,
  # `brand` and `t.vendor` are plain filters.
  defp lookalike_col do
    one_of([
      member_of(~w(color brand floor vendor band t.color t.u.brand)),
      map(tuple({ident(), member_of(~w(and or))}), fn {name, suffix} -> name <> suffix end)
    ])
  end

  test "P6 the model's limit is the parser's" do
    assert P.max_nesting() == 32
  end

  # One nested parameter per request: with two that are both too deep, the key
  # the error names is whichever the parameter map yields first.
  property "P6 a nested parameter is refused exactly when the model says so" do
    check all key <- member_of(~w(select and or not.and t.or t.not.and)),
              value <- parens(),
              max_runs: 500 do
      refused? = P.parse_request(pair(key, value)) == {:error, {:nesting_too_deep, key}}
      assert refused? == model_too_deep?(value)
    end
  end

  # A plain filter's value is never parsed recursively, so its parentheses are
  # not nesting, however many there are.
  property "P6 a plain filter is never refused for nesting" do
    check all col <- one_of([filter_col(), lookalike_col()]),
              value <- parens(),
              max_runs: 300 do
      refute match?(
               {:error, {:nesting_too_deep, _}},
               P.parse_request(pair(col, "eq." <> value))
             )
    end
  end

  # ---- P7: metamorphic properties ------------------------------------------
  #
  # Each compares two parses with each other and needs no oracle.

  # A logic tree that parses: `(col.op.value,…)` with plain members.
  defp good_logic do
    member =
      gen all col <- filter_col(), op <- member_of(~w(eq gt lt like)), v <- ident() do
        col <> "." <> op <> "." <> v
      end

    map(list_of(member, min_length: 1, max_length: 3), &("(" <> Enum.join(&1, ",") <> ")"))
  end

  # One parameter of a request: mostly ones that parse, with noise mixed in so
  # that errors are compared too. Never the key `zzz`, which the independence
  # property adds.
  defp param do
    one_of([
      tuple(
        {constant("select"),
         one_of([
           map(list_of(kw_ident(), min_length: 1, max_length: 4), &Enum.join(&1, ",")),
           noise()
         ])}
      ),
      tuple(
        {constant("order"),
         map(tuple({kw_ident(), member_of(["", ".asc", ".desc", ".desc.nullslast"])}), fn {c, m} ->
           c <> m
         end)}
      ),
      tuple({member_of(~w(limit offset)), map(integer(0..1000), &Integer.to_string/1)}),
      tuple({member_of(~w(and or)), one_of([good_logic(), logic_value()])}),
      tuple(
        {constant("columns"),
         map(list_of(ident(), min_length: 1, max_length: 3), &Enum.join(&1, ","))}
      ),
      tuple({filter_col(), map(filter_opval(), &elem(&1, 0))}),
      tuple({noise(), noise()})
    ])
    |> filter(fn {k, _v} -> k != "zzz" end)
  end

  # Parameters with distinct keys: repeated keys are order-sensitive by design.
  # A plain list with the repeats dropped, not `uniq_list_of/2`: at small
  # generation sizes most keys come from a handful of fixed ones, and
  # `uniq_list_of/2` then gives up with `TooManyDuplicatesError` on about one
  # seed in thirty (seed 20, for one).
  defp distinct_params do
    map(list_of(param(), min_length: 1, max_length: 6), &Enum.uniq_by(&1, fn {k, _v} -> k end))
  end

  # Every pair has an `=`, and no `&` is doubled or left dangling: an empty or
  # bare pair fails the whole request today, which a property comparing plans
  # must not take for a no-op. Tracked in
  # https://github.com/milmazz/bier/issues/205.
  defp qs(pairs), do: Enum.map_join(pairs, "&", fn {k, v} -> pair(k, v) end)

  defp encode_every_byte(s), do: for(<<b <- s>>, into: "", do: "%" <> Base.encode16(<<b>>))

  property "P7 the order of distinct parameters does not matter" do
    check all pairs <- distinct_params(),
              ranks <- list_of(integer(), length: length(pairs)),
              max_runs: 300 do
      shuffled = pairs |> Enum.zip(ranks) |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))
      assert P.parse_request(qs(shuffled)) == P.parse_request(qs(pairs))
    end
  end

  # `URI.encode_www_form/1` is the minimal encoding (a raw `+` is a space);
  # encoding every byte as `%XX`, key and value, means the same request.
  property "P7 percent-encoding every byte changes nothing" do
    check all pairs <- distinct_params(), max_runs: 300 do
      every_byte =
        Enum.map_join(pairs, "&", fn {k, v} ->
          encode_every_byte(k) <> "=" <> encode_every_byte(v)
        end)

      assert P.parse_request(every_byte) == P.parse_request(qs(pairs))
    end
  end

  # An unrelated filter changes `:filters` only (the plan also carries
  # `embed_filters`, `embed_orders`, `has_limit`, … which must not move), and a
  # request that does not parse fails the same way with it. Where in
  # `:filters` the new one lands is not asserted.
  property "P7 an unrelated filter changes the filters and nothing else" do
    {:ok, zzz} = P.parse_filter_expr("zzz", "eq.1")

    check all pairs <- distinct_params(), max_runs: 300 do
      case {P.parse_request(qs(pairs)), P.parse_request(qs(pairs) <> "&zzz=eq.1")} do
        {{:ok, plan}, {:ok, with_zzz}} ->
          assert Map.delete(with_zzz, :filters) == Map.delete(plan, :filters)
          assert Enum.sort(with_zzz.filters -- [zzz]) == Enum.sort(plan.filters)
          assert length(with_zzz.filters) == length(plan.filters) + 1

        {{:error, _} = error, other} ->
          assert other == error

        {{:ok, _}, other} ->
          flunk("adding zzz=eq.1 turned a parsed request into #{inspect(other)}")
      end
    end
  end

  # A repeated key follows the rule stated above `first_value/1` in the
  # template: the first `select`, `columns` and `on_conflict` count, the last
  # `limit` and `offset` count, and every occurrence of a filter or a logic
  # tree applies.

  # "Ignored" has no exception: `decode_query/1` keeps only the first `select`
  # (upstream's `lookupParam`), so a second one never reaches the nesting check
  # or the parser, however deep it nests. It used to refuse the request.
  test "P7 a second select is ignored, however deep it nests" do
    too_deep = String.duplicate("(", P.max_nesting() + 1)

    assert P.parse_request("select=a&select=((") == P.parse_request("select=a")
    assert P.parse_request("select=a&select=" <> too_deep) == P.parse_request("select=a")
  end

  property "P7 a second select, columns or on_conflict is ignored" do
    check all pairs <- distinct_params(),
              key <- member_of(~w(select columns on_conflict)),
              first <- map(list_of(ident(), min_length: 1, max_length: 3), &Enum.join(&1, ",")),
              second <- one_of([noise(), ident()]),
              max_runs: 300 do
      base = Enum.reject(pairs, &(elem(&1, 0) == key)) ++ [{key, first}]

      assert P.parse_request(qs(base ++ [{key, second}])) == P.parse_request(qs(base))
    end
  end

  property "P7 the last limit or offset counts" do
    check all pairs <- distinct_params(),
              key <- member_of(~w(limit offset)),
              first <- map(integer(0..1000), &Integer.to_string/1),
              second <- one_of([map(integer(-5..1000), &Integer.to_string/1), noise()]),
              max_runs: 300 do
      others = Enum.reject(pairs, &(elem(&1, 0) == key))

      assert P.parse_request(qs(others ++ [{key, first}, {key, second}])) ==
               P.parse_request(qs(others ++ [{key, second}]))
    end
  end

  # Each occurrence adds the node it would add on its own.
  property "P7 a repeated filter or logic tree adds its node" do
    check all pairs <- distinct_params(),
              {key, value} <-
                one_of([
                  tuple({filter_col(), map(filter_opval(), &elem(&1, 0))}),
                  tuple({member_of(~w(and or)), good_logic()})
                ]),
              second <-
                if(key in ~w(and or), do: good_logic(), else: map(filter_opval(), &elem(&1, 0))),
              max_runs: 300 do
      base = Enum.reject(pairs, &(elem(&1, 0) == key)) ++ [{key, value}]
      {:ok, %{filters: [node]}} = P.parse_request(pair(key, second))

      case P.parse_request(qs(base)) do
        {:ok, plan} ->
          assert {:ok, repeated} = P.parse_request(qs(base ++ [{key, second}]))
          assert Map.delete(repeated, :filters) == Map.delete(plan, :filters)
          assert Enum.sort(repeated.filters) == Enum.sort([node | plan.filters])

        {:error, _} = error ->
          assert P.parse_request(qs(base ++ [{key, second}])) == error
      end
    end
  end

  # The same for a filter or a logic tree scoped to an embed, which land under
  # the embed's path in `:embed_filters`. A repeated one used to keep only its
  # last value (see the comment above `reduce_embed_filters/1`).
  property "P7 a repeated embed-scoped filter or logic tree adds its node" do
    opval = map(filter_opval(), &elem(&1, 0))

    check all path <- list_of(ident(), min_length: 1, max_length: 2),
              {name, values} <-
                one_of([
                  tuple({filter_col(), list_of(opval, min_length: 2, max_length: 3)}),
                  tuple(
                    {member_of(~w(and or)), list_of(good_logic(), min_length: 2, max_length: 3)}
                  )
                ]),
              max_runs: 300 do
      key = Enum.join(path ++ [name], ".")

      alone =
        for value <- values do
          assert {:ok, %{filters: [node]}} = P.parse_request(pair(name, value))
          node
        end

      assert {:ok, plan} = P.parse_request(qs(Enum.map(values, &{key, &1})))
      assert plan.filters == []
      assert Map.keys(plan.embed_filters) == [path]
      assert Enum.sort(plan.embed_filters[path]) == Enum.sort(alone)
    end
  end

  # ---- P8: agreement with the documented regex -----------------------------
  #
  # `valid_identifier?/1` documents its character class (upstream's
  # `pFieldName`: letters, any codepoint above ASCII counting as one, digits,
  # `_`, `$`, space and dash, not starting with a space or a dash); the
  # generated parser must agree with it. `ident/0` and `noise/0` cannot tell the
  # two apart where they could differ (hyphens, uppercase after the first
  # character, a leading digit or `$`, a trailing newline), so this alphabet
  # puts those in, and the third branch ends an otherwise valid name on one of
  # them: from the alphabet alone a trailing newline after a valid name comes
  # about twice in a thousand. `\A…\z`, not `^…$`: `$` would accept a trailing
  # newline.

  property "P8 valid_identifier? agrees with its documented class" do
    alphabet = Enum.concat([?a..?z, ?A..?Z, ?0..?9, [?_, ?$, ?\s, ?-, ?\n, ?., ?", ?é]])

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
      assert P.valid_identifier?(s) ==
               Regex.match?(
                 ~r/\A[A-Za-z0-9_$\x{80}-\x{10FFFF}][A-Za-z0-9_$ \x{80}-\x{10FFFF}-]*\z/u,
                 s
               )
    end
  end
end
